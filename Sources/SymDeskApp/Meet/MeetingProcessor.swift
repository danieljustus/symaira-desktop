import Combine
import Foundation
import OSLog
import SymMeetCore

// In-process transcription of stored recordings, hosted by the Desktop app. It turns a meeting
// that `MeetingRecorder` stored (tracks, no transcript) into the Meet artifacts, so it reaches
// `symdesk meeting available` / `import`. The former `symmeet` program (removed in D4) drove the
// same library code, in the same order:
//
//   1. `TranscriptionPipeline.transcribeRecording`: the job lifecycle, incremental
//      `segments.raw.jsonl` writes and manifest publication of `symmeet transcribe`
//      (`TranscriptionPipeline.run`), for a meeting that already sits in the store. A reader
//      sees the meeting as transcribed only when `manifest.job.state` becomes `completed`,
//      which is written last, so a failed or cancelled job is never listed.
//   2. `PostRecordingPipeline.run(meetingID:numberOfSpeakers:forceRediarize:onProgress:)` with no
//      diarization engine: the call `symmeet process <id>` made.
//
// The speech model and language are the former `symmeet`'s defaults (`LocalWhisperKitBackend`).
// The data root is `SymMeetPaths().dataDirectory`; the job runs under the `DataRootLock`, so a
// concurrently running old `symmeet` (a user may still have it installed) cannot write into the
// store at the same time.
//
// Rules this type keeps (guarded by `MeetingProcessingIsolationTests`):
// - Only the entry points below start or stop a job, and only the Meetings screen's rows, the
//   menu bar status row, the recorder's stored hook and the quit flow call them.
// - An automatic start (`handleStoredRecording`) happens only when the model is already on this
//   Mac. A download happens only inside a job the user started with `beginTranscription`.
// - Processing reads the saved audio files. It never opens the microphone or the screen.
// - One job at a time.

/// A stored recording that has no transcript yet.
struct PendingRecording: Identifiable, Equatable, Sendable {
    let id: UUID
    let recordedAt: Date
}

enum ProcessingPhase: Equatable, Sendable {
    case preparing
    case transcribing
    case finishing
}

@MainActor
final class MeetingProcessor: ObservableObject {
    /// What the processor is doing right now. At most one job.
    enum Activity: Equatable, Sendable {
        case idle
        case downloadingModel(UUID, fraction: Double?)
        case running(UUID, ProcessingPhase, fraction: Double?)
        case stopping(UUID)

        var meetingID: UUID? {
            switch self {
            case .idle: nil
            case .downloadingModel(let id, _), .running(let id, _, _), .stopping(let id): id
            }
        }
    }

    @Published private(set) var activity: Activity = .idle
    /// Live recordings without a completed transcription job, newest first. Includes the one
    /// being processed.
    @Published private(set) var pending: [PendingRecording] = []
    /// Why the last job for a recording failed. Cleared when the user starts it again.
    @Published private(set) var failures: [UUID: String] = [:]
    /// `nil` until the first check.
    @Published private(set) var modelInstalled: Bool?
    /// Increments each time a job finishes with a transcript, so the Meetings screen reloads
    /// the import list.
    @Published private(set) var completedCount = 0
    /// Set when the store could not be listed. The list is then not shown as empty.
    @Published private(set) var storeError: String?

    /// Set while the app is quitting: a stored recording then waits instead of starting a job.
    var holdAutoStart = false

    var isBusy: Bool { activity != .idle }
    var modelDownloadBytes: Int64? { backend.modelDownloadBytes }

    private let dataRoot: URL
    private let backend: any RecordingTranscriptionBackend
    private let log = Logger(subsystem: "com.symaira.desktop", category: "transcription")
    private var job: Task<Void, Never>?
    private var autoStart: Task<Void, Never>?
    private var pipeline: TranscriptionPipeline?
    private var cancelRequested = false
    private var quitting = false

    init(
        dataRoot: URL = SymMeetPaths().dataDirectory,
        backend: any RecordingTranscriptionBackend = LocalWhisperKitBackend()
    ) {
        self.dataRoot = dataRoot
        self.backend = backend
    }

    // MARK: - Reading the store

    /// Rescans the Meet store and the model cache. Starts nothing and downloads nothing.
    func refresh() async {
        do {
            let list = try await MeetingStore(dataRoot: dataRoot).list()
            pending = list.meetings
                .filter {
                    $0.source == .liveCapture && !$0.audioTracks.isEmpty
                        && $0.job?.state != .completed
                }
                .sorted { $0.createdAt > $1.createdAt }
                .map { PendingRecording(id: $0.meetingID, recordedAt: $0.createdAt) }
            storeError = nil
        } catch {
            pending = []
            storeError = MeetingRecorder.describe(error)
        }
        // Presence only: this runs on every Meetings view open and after every job. The
        // SHA-256 check is made once, when a job starts (`run`).
        modelInstalled = await backend.isModelPresent()
    }

    // MARK: - Entry points

    /// The recorder stored a meeting. Starts a job only when the speech model is already on this
    /// Mac and nothing else is running; otherwise the recording waits in `pending` for the
    /// user's Transcribe. Never downloads.
    func handleStoredRecording(_ id: UUID) {
        autoStart = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            guard self.modelInstalled == true, !self.isBusy, !self.holdAutoStart, !self.quitting
            else { return }
            self.start(id, userInitiated: false)
        }
    }

    /// The user pressed Transcribe or Try Again. Downloads the model first when it is missing:
    /// pressing the button is the consent for that download. Ignored while another job runs.
    func beginTranscription(_ id: UUID) {
        start(id, userInitiated: true)
    }

    /// The user pressed Cancel on the running job (or its download).
    func cancelProcessing() {
        requestStop()
    }

    /// The app is quitting: refuse new jobs, stop the running one and wait for a safe stop.
    /// `false` when it did not settle within `timeout` seconds.
    func shutdownForQuit(timeout: TimeInterval) async -> Bool {
        quitting = true
        guard isBusy else { return true }
        requestStop()
        return await BoundedWait.run(timeout: timeout) { [self] in await waitUntilSettled() }
    }

    /// Waits for a pending automatic start and the job it started or any other running job.
    func waitUntilSettled() async {
        await autoStart?.value
        await job?.value
    }

    // MARK: - The job

    private func start(_ id: UUID, userInitiated: Bool) {
        guard !isBusy, !quitting else { return }
        failures[id] = nil
        cancelRequested = false
        // Busy from here on, so a second press is ignored while the job spins up.
        activity = .running(id, .preparing, fraction: nil)
        job = Task { [weak self] in
            await self?.run(id, userInitiated: userInitiated)
        }
    }

    private func run(_ id: UUID, userInitiated: Bool) async {
        var failure: String?
        var finished = false
        do {
            // The one SHA-256 check of this job. Its record (or the install's own, which ends in
            // the same check) is the proof the engine is built from, so the model is not hashed
            // again and an unverified model cannot be loaded.
            let record: VerifiedModelRecord
            if let verified = await backend.verifyModel() {
                record = verified
            } else {
                // Reached from an automatic start only when the cached model is present but
                // damaged; that path never downloads, the user's Try Again does.
                guard userInitiated else { throw JobStop.needsUserAction }
                activity = .downloadingModel(id, fraction: nil)
                record = try await backend.installModel { [weak self] fraction in
                    Task { @MainActor in self?.applyDownload(id, fraction) }
                }
                modelInstalled = true
            }
            try stopIfRequested()

            activity = .running(id, .preparing, fraction: nil)
            // An earlier run that died leaves its job active; make it restartable. This only
            // touches jobs whose lock owner is gone.
            _ = try? await JobRecovery(dataRoot: dataRoot).recoverAbandonedJobs()
            let prepared = try await backend.makeEngine(verified: record)
            try stopIfRequested()

            let pipeline = TranscriptionPipeline(dataRoot: dataRoot)
            self.pipeline = pipeline
            let outcome = try await pipeline.transcribeRecording(
                meetingID: id, engine: prepared.engine, modelID: prepared.modelID,
                modelVersion: prepared.modelVersion, language: nil,
                onProgress: { [weak self] progress in
                    Task { @MainActor in self?.apply(progress, id: id) }
                })
            self.pipeline = nil

            switch outcome.status {
            case .succeeded:
                activity = .running(id, .finishing, fraction: 1)
                await finishProcessing(id)
                finished = true
            case .cancelled, .cancelling, .interrupted:
                break
            default:
                failure = "Transcription ended in the state \(outcome.status.rawValue)."
            }
        } catch is CancellationError {
        } catch JobStop.requested {
        } catch {
            if !cancelRequested { failure = MeetingRecorder.describe(error) }
        }

        pipeline = nil
        if let failure { failures[id] = failure }
        if finished { completedCount += 1 }
        activity = .idle
        await refresh()
    }

    /// The call `symmeet process <id>` made. The transcript is complete and importable once the job
    /// has succeeded, so a problem here is logged and does not turn the job into a failure.
    private func finishProcessing(_ id: UUID) async {
        do {
            _ = try await PostRecordingPipeline(dataRoot: dataRoot).run(
                meetingID: id, numberOfSpeakers: nil, forceRediarize: false, onProgress: { _ in })
        } catch {
            log.error(
                "Post-recording state for \(id.uuidString, privacy: .public) was not written: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private enum JobStop: LocalizedError {
        case requested
        case needsUserAction

        var errorDescription: String? {
            switch self {
            case .requested: "The job was stopped."
            // Reached only by an automatic start, where the model is present but damaged. The row
            // then offers Try Again, which downloads it again (review N-4: say what happened and
            // name the button the user presses).
            case .needsUserAction: "The speech model on this Mac is damaged or incomplete. Press Try Again to download it again."
            }
        }
    }

    private func stopIfRequested() throws {
        if cancelRequested { throw JobStop.requested }
    }

    private func requestStop() {
        guard let id = activity.meetingID else { return }
        if case .stopping = activity { return }
        cancelRequested = true
        activity = .stopping(id)
        job?.cancel()
        forwardCancellation()
    }

    /// Asks the running pipeline to stop at a safe write boundary. The pipeline keeps a request
    /// that arrives before or while it starts (`transcribeRecording` does not reset it), and
    /// this is sent again with every progress event while the stop is pending, so no ordering
    /// of the unstructured hops can leave the job running after the user stopped it. The call
    /// is idempotent.
    private func forwardCancellation() {
        guard cancelRequested, let pipeline else { return }
        Task { await pipeline.requestCancellation() }
    }

    // MARK: - Progress

    private func applyDownload(_ id: UUID, _ fraction: Double) {
        guard case .downloadingModel(let current, let previous) = activity, current == id else { return }
        let value = min(1, max(0, fraction))
        if let previous, value < previous + 0.01, value < 1 { return }
        activity = .downloadingModel(id, fraction: value)
    }

    private func apply(_ progress: PipelineProgress, id: UUID) {
        // Forwards before the job-id guard below on purpose: the guard only keeps a late event
        // of an earlier job from changing the shown activity. These hops are unstructured, so
        // such an event can arrive after the next job started, but forwarding it is harmless:
        // `forwardCancellation` sends to `self.pipeline`, the pipeline of the job running now,
        // and only while `cancelRequested` is set, which `start` resets and only the user's
        // Cancel or the quit flow sets, for the job that was running at that moment.
        if cancelRequested { forwardCancellation() }
        guard case .running(let current, let phase, let fraction) = activity, current == id else { return }
        switch progress {
        case .phase(let next):
            let mapped: ProcessingPhase? =
                switch next {
                case .preparing: .preparing
                case .transcribing: .transcribing
                case .exporting: .finishing
                default: nil
                }
            if let mapped, mapped != phase {
                activity = .running(id, mapped, fraction: fraction)
            }
        case .progress(let value):
            let clamped = min(1, max(0, value))
            // Whole percent steps only, and never backwards, so the screen is not redrawn for
            // every segment.
            if let fraction, clamped < fraction + 0.01, clamped < 1 { return }
            if let fraction, clamped < fraction { return }
            activity = .running(id, phase, fraction: clamped)
        default:
            break
        }
    }
}
