import Combine
import Foundation
import SymMeetCapture
import SymMeetCore

// In-process meeting recording, hosted by the Desktop app. Ported from the
// Meet agent's `AgentModel` (meet/Sources/SymMeetAgent/AgentModel.swift) with
// the same states and transitions.
//
// Everything that imports a Meet module stays inside `Sources/SymDeskApp/Meet/`
// (guarded by `RecordingIsolationTests`). `ModelCatalog` and `ModelDescriptor`
// exist in both SymDeskCore and SymMeetCore; no file in this folder imports
// SymDeskCore, so the names never meet.
//
// Consent is an interactive human step: the only way into a running capture is
// `confirmConsent(attested:)` called from a button in the UI while the state is
// `.consentConfirmation`. Nothing else in the app, and no process boundary
// (URL scheme, intent, script, XPC, notification, MCP, CLI), reaches it.

/// The track files a finished capture produced.
struct CapturedTracks: Sendable, Equatable {
    var systemTrackURL: URL?
    var microphoneTrackURL: URL?
}

/// The slice of `CaptureSession` the recorder uses. `CaptureSession` is an
/// actor with a public initializer only, and its result type has no public
/// initializer, so tests substitute this seam instead of the real session.
protocol RecordingCaptureSession: Sendable {
    func start(configuration: CaptureSessionConfiguration) async throws
    func pause() async throws
    func resume() async throws
    func stop() async throws -> CapturedTracks
}

/// The production session: the Meet capture actor.
struct LiveRecordingSession: RecordingCaptureSession {
    private let session = CaptureSession()

    func start(configuration: CaptureSessionConfiguration) async throws {
        try await session.start(configuration: configuration)
    }

    func pause() async throws { try await session.pause() }

    func resume() async throws { try await session.resume() }

    func stop() async throws -> CapturedTracks {
        let result = try await session.stop()
        return CapturedTracks(
            systemTrackURL: result.systemTrackURL,
            microphoneTrackURL: result.microphoneTrackURL)
    }
}

@MainActor
final class MeetingRecorder: ObservableObject {
    enum State: Equatable, Sendable {
        case idle
        case permissionRequired
        case consentConfirmation
        case starting
        case recording(elapsed: TimeInterval)
        case paused(elapsed: TimeInterval)
        case stopping
        case failed(String)
        case completed(meetingID: UUID)
    }

    typealias SessionFactory = @MainActor () -> any RecordingCaptureSession

    /// File names of the two tracks, as the agent wrote them.
    static let systemTrackFileName = "system-audio.caf"
    static let microphoneTrackFileName = "microphone.caf"

    @Published private(set) var state: State = .idle
    @Published private(set) var microphoneAuthorized = false
    @Published private(set) var screenRecordingAuthorized = false
    /// A pause/resume error that did not end the capture. The session stays
    /// controllable (still recording or still paused); the panel shows this.
    @Published private(set) var controlNotice: String?

    /// Attach point for the later transcription/import package. Called on the
    /// main actor after the manifest and tracks are stored and the state has
    /// become `.completed`. Nothing is attached in this package.
    var onRecordingStored: (@MainActor (UUID) -> Void)?

    /// True while a capture is running or paused. Drives the menu bar item,
    /// the last-window-closed policy and the quit confirmation.
    var isActive: Bool {
        switch state {
        case .recording, .paused: true
        default: false
        }
    }

    /// True while a capture is starting or being saved. Quit waits for these.
    var isTransitioning: Bool {
        switch state {
        case .starting, .stopping: true
        default: false
        }
    }

    /// Where the audio of the current capture sits until it is stored.
    var activeStagingDirectory: URL? { stagingDirectory }

    /// Waits until the recorder is no longer starting or stopping. `false`
    /// when `timeout` seconds pass first.
    func waitUntilSettled(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isTransitioning {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// True once the user has moved past idle and the permission gate: purpose
    /// confirmed, capturing, finishing, or showing a result. Lets a screen
    /// reveal the flow panel without the user pressing the button again.
    var isFlowInProgress: Bool {
        switch state {
        case .idle, .permissionRequired: false
        default: true
        }
    }

    /// `mm:ss`, or `h:mm:ss` from one hour on.
    nonisolated static func formatElapsed(_ time: TimeInterval) -> String {
        let total = max(0, Int(time))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Where the meeting's folder is (or will be) in the Meet store.
    func meetingDirectory(for meetingID: UUID) -> URL {
        layout.meetingDirectory(meetingID.uuidString.lowercased())
    }

    private let permissionService: CapturePermissionService
    private let makeSession: SessionFactory
    private let layout: ArtifactLayout
    private let dataRoot: URL
    private let now: @Sendable () -> Date
    private let tickInterval: TimeInterval

    private var authorization: RecordingAuthorization?
    private var session: (any RecordingCaptureSession)?
    private var timer: Timer?
    private var recordingStartTime: Date?
    private var accumulatedDuration: TimeInterval = 0
    private var currentMeetingID: UUID?
    private var currentSessionID: UUID?
    private var currentConsentRecord: ConsentRecord?
    private var currentPurpose = ""
    private var consentShownAt: Date?
    private var stagingDirectory: URL?
    /// True while `pause()` or `resume()` awaits the session, so a second
    /// press is dropped instead of reaching the session twice.
    private var transitionInFlight = false

    init(
        permissionService: CapturePermissionService = CapturePermissionService(),
        makeSession: @escaping SessionFactory = { LiveRecordingSession() },
        dataRoot: URL = SymMeetPaths().dataDirectory,
        now: @escaping @Sendable () -> Date = { Date() },
        tickInterval: TimeInterval = 1
    ) {
        self.permissionService = permissionService
        self.makeSession = makeSession
        self.dataRoot = dataRoot
        self.layout = ArtifactLayout(dataRoot: dataRoot)
        self.now = now
        self.tickInterval = tickInterval
    }

    // MARK: - Permissions

    /// Reads the current status without prompting.
    func checkPermissions() async {
        let snapshot = await permissionService.currentStatus()
        microphoneAuthorized = snapshot.microphone.status == .authorized
        screenRecordingAuthorized = snapshot.screenRecording.status == .authorized

        if snapshot.allAuthorized {
            if case .permissionRequired = state { state = .idle }
        } else {
            // Never pull a running, finishing or finished flow back to the gate.
            switch state {
            case .idle, .permissionRequired: state = .permissionRequired
            default: break
            }
        }
    }

    /// Shows the system prompt only when the user presses the button.
    func requestMicrophonePermission() async {
        _ = await permissionService.requestMicrophoneAccess()
        await checkPermissions()
    }

    /// Shows the system prompt only when the user presses the button.
    func requestScreenRecordingPermission() async {
        await permissionService.requestScreenRecordingAccess()
        await checkPermissions()
    }

    // MARK: - Recording flow

    /// Step 1: purpose entered, permissions checked. Moves to the consent
    /// confirmation or back to the permission gate. Starts nothing.
    func initiateRecording(purpose: String) async {
        guard canBeginFlow else { return }
        await checkPermissionsForFlow()
        guard microphoneAuthorized && screenRecordingAuthorized else {
            state = .permissionRequired
            return
        }
        currentPurpose = purpose
        consentShownAt = now()
        state = .consentConfirmation
    }

    func cancelConsent() {
        guard case .consentConfirmation = state else { return }
        state = .idle
    }

    /// Step 2 and the only way into a capture. The UI calls this from the
    /// consent confirmation button; it is a no-op in any other state.
    func confirmConsent(attested: Bool) async {
        guard case .consentConfirmation = state else { return }
        state = .starting

        let meetingID = UUID()
        let sessionID = UUID()
        currentMeetingID = meetingID
        currentSessionID = sessionID

        let authorization = RecordingAuthorization(
            authorizer: InteractiveConsentAuthorizer(
                attested: attested, noticeAt: consentShownAt ?? now()),
            now: now)
        self.authorization = authorization

        let scope = RecordingScope(meetingID: meetingID, purpose: currentPurpose)
        do {
            let consent = try await authorization.requestAuthorization(
                sessionID: sessionID, scope: scope)
            currentConsentRecord = consent

            // The store refuses to create a meeting directory that exists, and
            // the capture session creates its output directory on start. Capture
            // into a hidden staging directory next to the meetings (the store's
            // listing skips it) and move the tracks in after the manifest exists.
            let staging = layout.meetingsDirectory.appending(
                path: ".recording-\(meetingID.uuidString.lowercased())",
                directoryHint: .isDirectory)
            stagingDirectory = staging

            let configuration = CaptureSessionConfiguration(
                sessionID: sessionID,
                authorization: consent,
                systemAudio: .allOutputs,
                microphone: .defaultDevice,
                outputDirectory: staging
            )

            let session = makeSession()
            self.session = session

            try await authorization.startRecording(sessionID: sessionID, authorization: consent)
            try await session.start(configuration: configuration)

            recordingStartTime = now()
            accumulatedDuration = 0
            state = .recording(elapsed: 0)
            startTimer()
        } catch {
            state = .failed(error.localizedDescription)
            cleanup()
        }
    }

    /// Pauses a running capture. State is re-checked after the await: a Stop
    /// pressed meanwhile (`.stopping`) is never overwritten, a duplicate press
    /// is a no-op, and an error keeps the capture running with a notice rather
    /// than leaving `.failed` while the session is still held.
    func pause() async {
        guard case .recording = state, let session, !transitionInFlight else { return }
        transitionInFlight = true
        defer { transitionInFlight = false }
        do {
            try await session.pause()
            guard case .recording = state else { return }
            stopTimer()
            if let start = recordingStartTime {
                accumulatedDuration += now().timeIntervalSince(start)
            }
            recordingStartTime = nil
            controlNotice = nil
            state = .paused(elapsed: accumulatedDuration)
        } catch {
            guard case .recording = state else { return }
            controlNotice = "Could not pause. The recording is still running. "
                + Self.describe(error)
        }
    }

    /// Resumes a paused capture. Same rules as `pause()`.
    func resume() async {
        guard case .paused = state, let session, !transitionInFlight else { return }
        transitionInFlight = true
        defer { transitionInFlight = false }
        do {
            try await session.resume()
            guard case .paused = state else { return }
            recordingStartTime = now()
            controlNotice = nil
            state = .recording(elapsed: accumulatedDuration)
            startTimer()
        } catch {
            guard case .paused = state else { return }
            controlNotice = "Could not resume. The recording is still paused. "
                + Self.describe(error)
        }
    }

    /// Stops the capture and stores the meeting. A no-op unless a capture is
    /// running or paused, so a second press while stopping does nothing.
    func stop() async {
        guard isActive, let session, let authorization,
            let meetingID = currentMeetingID, let sessionID = currentSessionID
        else { return }
        state = .stopping
        stopTimer()

        do {
            let result = try await session.stop()
            try await authorization.stopRecording(sessionID: sessionID)
            try await storeMeeting(meetingID: meetingID, result: result)
            state = .completed(meetingID: meetingID)
            cleanup()
            onRecordingStored?(meetingID)
        } catch {
            let kept = stagingDirectory.map { " The recorded audio is kept in \($0.path)." } ?? ""
            state = .failed(error.localizedDescription + kept)
            cleanup()
        }
    }

    /// Dismisses a finished or failed flow. Ignored while a capture is active.
    func resetToIdle() {
        guard !isActive else { return }
        switch state {
        case .starting, .stopping, .consentConfirmation:
            return
        default:
            state = .idle
        }
    }

    // MARK: - Storage

    /// Writes the manifest exactly as the agent did (same fields, same track
    /// names, `live_capture` source, `keep` retention) through `MeetingStore`
    /// and moves the captured tracks next to it.
    private func storeMeeting(meetingID: UUID, result: CapturedTracks) async throws {
        var audioTracks: [AudioTrack] = []
        var moves: [(URL, String)] = []
        if let url = result.systemTrackURL {
            audioTracks.append(
                AudioTrack(
                    trackID: UUID(), kind: .system, relativePath: Self.systemTrackFileName))
            moves.append((url, Self.systemTrackFileName))
        }
        if let url = result.microphoneTrackURL {
            audioTracks.append(
                AudioTrack(
                    trackID: UUID(), kind: .microphone, relativePath: Self.microphoneTrackFileName))
            moves.append((url, Self.microphoneTrackFileName))
        }

        let consentStatus: ConsentStatus =
            (currentConsentRecord?.operatorAttested ?? false) ? .authorized : .required
        let stamp = now()
        let manifest = MeetingManifest(
            meetingID: meetingID,
            source: .liveCapture,
            createdAt: stamp,
            updatedAt: stamp,
            audioTracks: audioTracks,
            consent: ConsentState(
                status: consentStatus,
                authorizedAt: currentConsentRecord?.noticeAt ?? stamp,
                expiresAt: currentConsentRecord?.expiresAt ?? stamp
            ),
            retention: RetentionMetadata(policy: .keep)
        )

        let store = MeetingStore(dataRoot: dataRoot)
        try await store.create(manifest)

        let meetingDirectory = layout.meetingDirectory(meetingID.uuidString.lowercased())
        for (source, name) in moves {
            try FileManager.default.moveItem(
                at: source,
                to: meetingDirectory.appending(path: name, directoryHint: .notDirectory))
        }
        if let staging = stagingDirectory {
            try? FileManager.default.removeItem(at: staging)
        }
    }

    // MARK: - Timer

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.updateElapsed() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateElapsed() {
        guard let start = recordingStartTime, case .recording = state else { return }
        state = .recording(elapsed: accumulatedDuration + now().timeIntervalSince(start))
    }

    private func cleanup() {
        stopTimer()
        authorization = nil
        session = nil
        recordingStartTime = nil
        accumulatedDuration = 0
        controlNotice = nil
        currentConsentRecord = nil
        currentSessionID = nil
        currentMeetingID = nil
        stagingDirectory = nil
    }

    // MARK: - Helpers

    /// An error as one sentence: trimmed, ending in a full stop, so messages
    /// built from it never read "..stop.. ." or run two sentences together.
    nonisolated static func describe(_ error: Error) -> String {
        sentence(error.localizedDescription)
    }

    nonisolated static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return "" }
        return ".!?".contains(last) ? trimmed : trimmed + "."
    }

    private var canBeginFlow: Bool {
        switch state {
        case .idle, .permissionRequired: true
        default: false
        }
    }

    /// Like `checkPermissions()` but leaves the state alone: the flow decides.
    private func checkPermissionsForFlow() async {
        let snapshot = await permissionService.currentStatus()
        microphoneAuthorized = snapshot.microphone.status == .authorized
        screenRecordingAuthorized = snapshot.screenRecording.status == .authorized
    }
}

/// Mints the interactive decision from the UI's confirmation. `attested` is
/// `true` only when the user pressed the confirm button. `noticeAt` is the
/// moment the consent step was shown. The agent used `Date()` evaluated inside
/// this call, which is later than the `requestedAt` that
/// `RecordingAuthorization` compares it with (`noticeAt <= requestedAt`).
private struct InteractiveConsentAuthorizer: InteractiveRecordingAuthorizer, Sendable {
    let attested: Bool
    let noticeAt: Date

    func requestAuthorization(
        for request: RecordingAuthorizationRequest
    ) async throws -> InteractiveAuthorizationDecision {
        InteractiveAuthorizationDecision(
            operatorAttested: attested,
            noticeAt: noticeAt,
            scope: request.scope,
            expiresAt: request.requestedAt.addingTimeInterval(300)
        )
    }
}
