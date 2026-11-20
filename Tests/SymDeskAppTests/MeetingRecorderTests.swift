@preconcurrency import AVFoundation
import Combine
import SymMeetCapture
import SymMeetCore
import XCTest

@testable import SymDesk

/// Ported from the Meet agent's `AgentModelTests` and extended. Everything runs
/// on fakes: no TCC prompt, no audio device, no real capture.
@MainActor
final class MeetingRecorderTests: XCTestCase {
    // MARK: Fakes

    private struct FakeMicrophone: MicrophoneAuthorizationProvider {
        var status: AVAuthorizationStatus
        var requestResult = true
        func authorizationStatus() -> AVAuthorizationStatus { status }
        func requestAccess() async -> Bool { requestResult }
    }

    private actor FakeScreenRecording: ScreenRecordingAuthorizationProvider {
        let authorized: Bool
        private(set) var requestCount = 0
        init(authorized: Bool) { self.authorized = authorized }
        nonisolated func isAuthorized() -> Bool { authorized }
        func requestAuthorization() async { requestCount += 1 }
    }

    /// Counts calls and mimics what the real session does on start: it creates
    /// its output directory and writes both tracks there.
    private actor FakeSession: RecordingCaptureSession {
        struct NotActive: LocalizedError { var errorDescription: String? { "capture session is not active" } }
        private(set) var calls: [String] = []
        private(set) var configuration: CaptureSessionConfiguration?
        var failOnStop = false
        var failOnPause = false
        var failOnResume = false
        var failOnStart = false
        var dropMicrophone = false
        var pauseDelay: Duration = .zero
        var stopDelay: Duration = .zero
        /// When set, `stop()` waits for one element before it finishes. A test opens the gate, so the
        /// timing of a stop is the test's, not the clock's (review item 5: no wall-clock race).
        var stopGate: AsyncStream<Void>?
        /// Mirrors the real session: pausing twice throws.
        private var isPaused = false

        func setFailOnStop(_ value: Bool) { failOnStop = value }
        func setFailOnPause(_ value: Bool) { failOnPause = value }
        func setFailOnResume(_ value: Bool) { failOnResume = value }
        func setFailOnStart(_ value: Bool) { failOnStart = value }
        func setDropMicrophone(_ value: Bool) { dropMicrophone = value }
        func setPauseDelay(_ value: Duration) { pauseDelay = value }
        func setStopDelay(_ value: Duration) { stopDelay = value }
        func setStopGate(_ gate: AsyncStream<Void>?) { stopGate = gate }

        func start(configuration: CaptureSessionConfiguration) async throws {
            calls.append("start")
            self.configuration = configuration
            try FileManager.default.createDirectory(
                at: configuration.outputDirectory, withIntermediateDirectories: true)
            for name in ["system-audio.caf", "microphone.caf"] {
                let url = configuration.outputDirectory.appending(path: name)
                FileManager.default.createFile(atPath: url.path, contents: Data("audio".utf8))
            }
            if failOnStart { throw StartBoom() }
        }

        struct StartBoom: LocalizedError { var errorDescription: String? { "device unavailable" } }

        func pause() async throws {
            calls.append("pause")
            if failOnPause { throw NotActive() }
            if isPaused { throw NotActive() }
            isPaused = true
            if pauseDelay > .zero { try await Task.sleep(for: pauseDelay) }
        }

        func resume() async throws {
            calls.append("resume")
            if failOnResume { throw NotActive() }
            guard isPaused else { throw NotActive() }
            isPaused = false
        }

        func stop() async throws -> CapturedTracks {
            calls.append("stop")
            if let gate = stopGate { for await _ in gate { break } }
            if stopDelay > .zero { try await Task.sleep(for: stopDelay) }
            struct Boom: LocalizedError { var errorDescription: String? { "disk full" } }
            if failOnStop { throw Boom() }
            let directory = configuration!.outputDirectory
            if dropMicrophone {
                try? FileManager.default.removeItem(at: directory.appending(path: "microphone.caf"))
            }
            return CapturedTracks(
                systemTrackURL: directory.appending(path: "system-audio.caf"),
                microphoneTrackURL: directory.appending(path: "microphone.caf"))
        }
    }

    /// Starts at the real current time: `RecordingAuthorization` compares the
    /// consent times with the clock it is given, which is this one.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date()
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    @MainActor
    private final class Harness {
        let session = FakeSession()
        let screen: FakeScreenRecording
        let clock = Clock()
        let dataRoot: URL
        let recorder: MeetingRecorder

        init(
            mic: AVAuthorizationStatus = .authorized, screen authorized: Bool = true,
            tickInterval: TimeInterval = 3600,
            finalizeHook: @escaping MeetingFinalizer.Hook = { _ in }
        ) {
            dataRoot = FileManager.default.temporaryDirectory
                .appending(path: "meeting-recorder-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            screen = FakeScreenRecording(authorized: authorized)
            let service = CapturePermissionService(
                microphoneProvider: FakeMicrophone(status: mic),
                screenRecordingProvider: screen)
            let session = self.session
            let clock = self.clock
            recorder = MeetingRecorder(
                permissionService: service,
                makeSession: { session },
                dataRoot: dataRoot,
                now: { clock.now },
                tickInterval: tickInterval,
                finalizeHook: finalizeHook)
        }

        deinit { try? FileManager.default.removeItem(at: dataRoot) }
    }

    // MARK: Ported agent tests

    func testInitUnauthorizedBecomesPermissionRequired() async {
        let h = Harness(mic: .denied, screen: false)
        XCTAssertEqual(h.recorder.state, .idle)
        await h.recorder.checkPermissions()
        XCTAssertEqual(h.recorder.state, .permissionRequired)
    }

    func testInitAuthorizedStaysIdle() async {
        let h = Harness()
        await h.recorder.checkPermissions()
        XCTAssertEqual(h.recorder.state, .idle)
        XCTAssertTrue(h.recorder.microphoneAuthorized)
        XCTAssertTrue(h.recorder.screenRecordingAuthorized)
    }

    func testStartFlowReachesConsentAndCancels() async {
        let h = Harness()
        XCTAssertEqual(h.recorder.state, .idle)

        await h.recorder.initiateRecording(purpose: "Test Meeting")
        XCTAssertEqual(h.recorder.state, .consentConfirmation)

        h.recorder.cancelConsent()
        XCTAssertEqual(h.recorder.state, .idle)
        let calls = await h.session.calls
        XCTAssertEqual(calls, [])
    }

    // MARK: Permissions

    func testDeniedPermissionBlocksTheFlow() async {
        for (mic, screen) in [
            (AVAuthorizationStatus.denied, true), (.authorized, false), (.notDetermined, false),
        ] {
            let h = Harness(mic: mic, screen: screen)
            await h.recorder.initiateRecording(purpose: "Blocked")
            XCTAssertEqual(h.recorder.state, .permissionRequired, "mic \(mic.rawValue) screen \(screen)")
            await h.recorder.confirmConsent(attested: true)
            XCTAssertEqual(h.recorder.state, .permissionRequired)
            let calls = await h.session.calls
            XCTAssertEqual(calls, [])
        }
    }

    func testPermissionsAreRequestedOnlyWhenTheUserAsks() async {
        let h = Harness(mic: .notDetermined, screen: false)
        await h.recorder.checkPermissions()
        await h.recorder.initiateRecording(purpose: "No prompt")
        let before = await h.screen.requestCount
        XCTAssertEqual(before, 0, "checking and starting the flow must not request access")

        await h.recorder.requestScreenRecordingPermission()
        let after = await h.screen.requestCount
        XCTAssertEqual(after, 1)
    }

    func testGrantingPermissionsLeavesTheGate() async {
        let h = Harness(mic: .denied, screen: false)
        await h.recorder.checkPermissions()
        XCTAssertEqual(h.recorder.state, .permissionRequired)
        // A second recorder over fully authorized fakes models the user
        // granting access and pressing "Check Again".
        let granted = Harness()
        await granted.recorder.checkPermissions()
        XCTAssertEqual(granted.recorder.state, .idle)
    }

    // MARK: Consent is the only path into a capture

    func testConfirmConsentOutsideTheConsentStateIsANoOp() async {
        let h = Harness()
        await h.recorder.confirmConsent(attested: true)
        XCTAssertEqual(h.recorder.state, .idle)

        let blocked = Harness(mic: .denied, screen: false)
        await blocked.recorder.checkPermissions()
        await blocked.recorder.confirmConsent(attested: true)
        XCTAssertEqual(blocked.recorder.state, .permissionRequired)

        for harness in [h, blocked] {
            let calls = await harness.session.calls
            XCTAssertEqual(calls, [])
        }
    }

    func testNothingButConfirmConsentStartsACapture() async {
        let h = Harness()
        await h.recorder.checkPermissions()
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.pause()
        await h.recorder.resume()
        await h.recorder.stop()
        h.recorder.cancelConsent()
        await h.recorder.initiateRecording(purpose: "Weekly")
        h.recorder.resetToIdle()
        let calls = await h.session.calls
        XCTAssertEqual(calls, [], "only confirmConsent may reach the capture session")
    }

    func testConfirmConsentStartsRecording() async throws {
        let h = Harness()
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)

        XCTAssertEqual(h.recorder.state, .recording(elapsed: 0))
        XCTAssertTrue(h.recorder.isActive)
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start"])
        let started = await h.session.configuration
        let configuration = try XCTUnwrap(started)
        XCTAssertTrue(configuration.authorization.operatorAttested)
        XCTAssertEqual(configuration.authorization.scope.purpose, "Weekly")
        XCTAssertTrue(
            configuration.outputDirectory.path.hasPrefix(
                h.dataRoot.appending(path: "meetings").standardizedFileURL.path))
    }

    func testUnattestedConsentFailsWithoutStartingACapture() async {
        let h = Harness()
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: false)

        guard case .failed = h.recorder.state else {
            return XCTFail("expected .failed, got \(h.recorder.state)")
        }
        let calls = await h.session.calls
        XCTAssertEqual(calls, [])
        XCTAssertFalse(h.recorder.isActive)
    }

    func testSecondConfirmWhileStartingOrRecordingDoesNotStartAgain() async {
        let h = Harness()
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
        await h.recorder.confirmConsent(attested: true)
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start"])
    }

    // MARK: Transitions

    func testPauseResumeAndStopTransitions() async {
        let h = Harness()
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
        XCTAssertEqual(h.recorder.state, .recording(elapsed: 0))

        h.clock.advance(5)
        await h.recorder.pause()
        XCTAssertEqual(h.recorder.state, .paused(elapsed: 5))
        XCTAssertTrue(h.recorder.isActive)

        h.clock.advance(100)  // time spent paused does not count
        await h.recorder.resume()
        XCTAssertEqual(h.recorder.state, .recording(elapsed: 5))

        h.clock.advance(3)
        await h.recorder.stop()
        guard case .completed = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
        XCTAssertFalse(h.recorder.isActive)
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start", "pause", "resume", "stop"])
    }

    func testStopFromPausedAndTransitionsOutOfOrderAreIgnored() async {
        let h = Harness()
        await h.recorder.pause()
        await h.recorder.resume()
        await h.recorder.stop()
        XCTAssertEqual(h.recorder.state, .idle)

        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
        await h.recorder.resume()  // not paused
        XCTAssertEqual(h.recorder.state, .recording(elapsed: 0))
        await h.recorder.pause()
        await h.recorder.pause()  // already paused
        await h.recorder.stop()
        await h.recorder.stop()  // already finished
        guard case .completed = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start", "pause", "stop"])
    }

    func testQuitConfirmationFollowsTheRecorderThroughTheFlow() async {
        func decision(_ h: Harness) -> LifecyclePolicy.QuitDecision {
            LifecyclePolicy.quitDecision(recordingActive: h.recorder.isActive)
        }
        let h = Harness()
        XCTAssertEqual(decision(h), .terminateNow)  // idle
        await h.recorder.initiateRecording(purpose: "Weekly")
        XCTAssertEqual(decision(h), .terminateNow)  // consent step
        await h.recorder.confirmConsent(attested: true)
        XCTAssertEqual(decision(h), .confirmStopAndQuit)  // recording
        await h.recorder.pause()
        XCTAssertEqual(decision(h), .confirmStopAndQuit)  // paused
        await h.recorder.resume()
        await h.recorder.stop()
        XCTAssertEqual(decision(h), .terminateNow)  // completed
    }

    func testFailedStopReportsTheErrorAndKeepsTheAudio() async throws {
        let h = Harness()
        await h.session.setFailOnStop(true)
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
        await h.recorder.stop()

        guard case .failed(let message) = h.recorder.state else {
            return XCTFail("expected .failed, got \(h.recorder.state)")
        }
        XCTAssertTrue(message.contains("disk full"))
        XCTAssertFalse(h.recorder.isActive)
        h.recorder.resetToIdle()
        XCTAssertEqual(h.recorder.state, .idle)
    }

    // MARK: Pause and resume never orphan a capture (review I1)

    private func startRecording(_ h: Harness) async {
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
    }

    func testDoublePauseIsOneTransitionNotAFailure() async {
        let h = Harness()
        await h.session.setPauseDelay(.milliseconds(40))
        await startRecording(h)
        let first = Task { await h.recorder.pause() }
        let second = Task { await h.recorder.pause() }
        await first.value
        await second.value
        XCTAssertEqual(h.recorder.state, .paused(elapsed: 0))
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start", "pause"], "the duplicate press must not reach the session")
        XCTAssertTrue(h.recorder.isActive)
    }

    func testDoubleResumeIsOneTransitionNotAFailure() async {
        let h = Harness()
        await startRecording(h)
        await h.recorder.pause()
        let first = Task { await h.recorder.resume() }
        let second = Task { await h.recorder.resume() }
        await first.value
        await second.value
        XCTAssertEqual(h.recorder.state, .recording(elapsed: 0))
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start", "pause", "resume"])
    }

    func testPauseThatThrowsKeepsTheSessionControllable() async {
        let h = Harness()
        await startRecording(h)
        await h.session.setFailOnPause(true)
        await h.recorder.pause()

        XCTAssertEqual(h.recorder.state, .recording(elapsed: 0), "still recording, not failed")
        XCTAssertTrue(h.recorder.isActive, "menu bar item and quit confirmation must stay")
        XCTAssertEqual(
            LifecyclePolicy.quitDecision(recordingActive: h.recorder.isActive),
            .confirmStopAndQuit)
        XCTAssertNotNil(h.recorder.controlNotice, "the error is visible")
        XCTAssertTrue(h.recorder.controlNotice?.contains("pause") ?? false)

        await h.session.setFailOnPause(false)
        await h.recorder.pause()
        XCTAssertEqual(h.recorder.state, .paused(elapsed: 0))
        XCTAssertNil(h.recorder.controlNotice, "a later success clears the notice")

        await h.recorder.stop()
        guard case .completed = h.recorder.state else {
            return XCTFail("Stop must still work, got \(h.recorder.state)")
        }
        XCTAssertNil(h.recorder.controlNotice)
    }

    func testResumeThatThrowsStaysPausedAndStopStillSaves() async {
        let h = Harness()
        await startRecording(h)
        await h.recorder.pause()
        await h.session.setFailOnResume(true)
        await h.recorder.resume()

        XCTAssertEqual(h.recorder.state, .paused(elapsed: 0))
        XCTAssertTrue(h.recorder.isActive)
        XCTAssertNotNil(h.recorder.controlNotice)

        await h.recorder.stop()
        guard case .completed = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
    }

    func testStopDuringAPauseInFlightIsNotOverwritten() async throws {
        let h = Harness()
        await h.session.setPauseDelay(.milliseconds(60))
        await h.session.setStopDelay(.milliseconds(300))
        await startRecording(h)
        let pausing = Task { await h.recorder.pause() }
        try await Task.sleep(for: .milliseconds(10))
        let stopping = Task { await h.recorder.stop() }
        // The pause finishes at ~60 ms; the stop is still saving then.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(h.recorder.state, .stopping, "a finished pause must not clobber .stopping")
        await pausing.value
        await stopping.value
        guard case .completed = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
    }

    func testStopWhileStoppingIsANoOp() async throws {
        let h = Harness()
        await h.session.setStopDelay(.milliseconds(120))
        await startRecording(h)
        let first = Task { await h.recorder.stop() }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(h.recorder.state, .stopping)
        await h.recorder.stop()
        await h.recorder.pause()
        await h.recorder.resume()
        XCTAssertEqual(h.recorder.state, .stopping)
        await first.value
        let calls = await h.session.calls
        XCTAssertEqual(calls.filter { $0 == "stop" }.count, 1)
    }

    // MARK: Transitional states (review I2)

    func testStartingAndStoppingCountAsTransitioning() async throws {
        let h = Harness()
        XCTAssertFalse(h.recorder.isTransitioning)
        await h.session.setStopDelay(.milliseconds(200))
        await startRecording(h)
        XCTAssertFalse(h.recorder.isTransitioning)
        let stopping = Task { await h.recorder.stop() }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(h.recorder.state, .stopping)
        XCTAssertTrue(h.recorder.isTransitioning)
        XCTAssertEqual(
            LifecyclePolicy.quitDecision(
                recordingActive: h.recorder.isActive, transitioning: h.recorder.isTransitioning),
            .waitForTransition, "Quit must wait while the recording is saved")
        XCTAssertNotNil(h.recorder.activeStagingDirectory)
        await stopping.value
        XCTAssertFalse(h.recorder.isTransitioning)
    }

    func testWaitUntilSettledReturnsAfterTheSaveAndTimesOutOtherwise() async throws {
        let h = Harness()
        // The save waits at the gate until the test opens it, so "still saving" holds for as long
        // as the test needs, however loaded the machine is (no sleep-versus-timeout race).
        let (gate, open) = AsyncStream<Void>.makeStream()
        defer { open.finish() }
        await h.session.setStopGate(gate)
        await startRecording(h)
        let stopping = Task { await h.recorder.stop() }
        var polls = 0
        while await !h.session.calls.contains("stop"), polls < 2000 {
            polls += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        let stopStarted = await h.session.calls.contains("stop")
        XCTAssertTrue(stopStarted, "the stop reached the session")
        let tooShort = await h.recorder.waitUntilSettled(timeout: 0.05)
        XCTAssertFalse(tooShort, "a bounded wait gives up and reports it")
        open.yield(())
        let settled = await h.recorder.waitUntilSettled(timeout: 10)
        XCTAssertTrue(settled)
        guard case .completed = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
        await stopping.value
        let idle = await Harness().recorder.waitUntilSettled(timeout: 0)
        XCTAssertTrue(idle, "nothing to wait for when idle")
    }

    // MARK: Storage

    /// The store refuses to create a directory that exists, and the capture
    /// session creates its output directory first. This is why the recorder
    /// captures into a staging directory.
    func testStoreRefusesAnExistingMeetingDirectory() async throws {
        let h = Harness()
        let store = MeetingStore(dataRoot: h.dataRoot)
        let id = UUID()
        let layout = await store.layout
        try FileManager.default.createDirectory(
            at: layout.meetingDirectory(id.uuidString.lowercased()),
            withIntermediateDirectories: true)
        let manifest = MeetingManifest(
            meetingID: id, source: .liveCapture, createdAt: Date(), updatedAt: Date(),
            consent: ConsentState(status: .authorized), retention: RetentionMetadata(policy: .keep))
        do {
            try await store.create(manifest)
            XCTFail("create must refuse an existing directory")
        } catch StoreError.alreadyExists {
        }
    }

    func testStopWritesTheManifestTheAgentWrote() async throws {
        let h = Harness()
        var stored: UUID?
        h.recorder.onRecordingStored = { stored = $0 }
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)
        await h.recorder.stop()

        guard case .completed(let meetingID) = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
        XCTAssertEqual(stored, meetingID)

        let directory = h.dataRoot.appending(
            path: "meetings/\(meetingID.uuidString.lowercased())", directoryHint: .isDirectory)
        XCTAssertEqual(h.recorder.meetingDirectory(for: meetingID).standardizedFileURL, directory.standardizedFileURL)

        // Field names are the ones of meet's Codable types (MeetingManifest,
        // AudioTrack, ConsentState, RetentionMetadata): snake_case contract keys.
        let data = try Data(contentsOf: directory.appending(path: "manifest.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let required: Set<String> = [
            "schema_version", "meeting_id", "source", "created_at", "updated_at",
            "audio_tracks", "consent", "retention",
        ]
        let allowed = required.union([
            "original_asset", "original_asset_metadata", "language", "job",
        ])
        XCTAssertTrue(required.isSubset(of: Set(json.keys)), "missing: \(required.subtracting(json.keys))")
        XCTAssertTrue(Set(json.keys).isSubset(of: allowed), "unexpected: \(Set(json.keys).subtracting(allowed))")
        XCTAssertEqual(json["schema_version"] as? Int, 1)
        XCTAssertEqual(json["meeting_id"] as? String, meetingID.uuidString)
        XCTAssertEqual(json["source"] as? String, "live_capture")

        let tracks = try XCTUnwrap(json["audio_tracks"] as? [[String: Any]])
        XCTAssertEqual(tracks.count, 2)
        for track in tracks {
            XCTAssertEqual(Set(track.keys), ["track_id", "kind", "relative_path"])
        }
        XCTAssertEqual(
            Set(tracks.compactMap { $0["relative_path"] as? String }),
            ["system-audio.caf", "microphone.caf"])
        XCTAssertEqual(
            Set(tracks.compactMap { $0["kind"] as? String }), ["system", "microphone"])

        let consent = try XCTUnwrap(json["consent"] as? [String: Any])
        XCTAssertEqual(consent["status"] as? String, "authorized")
        XCTAssertNotNil(consent["authorized_at"])
        XCTAssertNotNil(consent["expires_at"])
        let retention = try XCTUnwrap(json["retention"] as? [String: Any])
        XCTAssertEqual(retention["policy"] as? String, "keep")

        // Same files the store creates, plus the tracks; staging is gone.
        for name in [
            "manifest.json", "events.jsonl", "segments.raw.jsonl", "segments.edited.jsonl",
            "turns.raw.jsonl", "transcript.md", "system-audio.caf", "microphone.caf",
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directory.appending(path: name).path), name)
        }
        let meetings = try FileManager.default.contentsOfDirectory(
            at: directory.deletingLastPathComponent(), includingPropertiesForKeys: nil,
            options: [])
        XCTAssertEqual(meetings.map(\.lastPathComponent), [meetingID.uuidString.lowercased()])

        // The store, and with it the Rust `symdesk meeting` readers, accept it.
        let store = MeetingStore(dataRoot: h.dataRoot)
        let loaded = try await store.load(meetingID: meetingID.uuidString)
        XCTAssertEqual(loaded.audioTracks.count, 2)
        let list = try await store.list()
        XCTAssertEqual(list.meetings.map(\.meetingID), [meetingID])
        XCTAssertTrue(list.diagnostics.isEmpty)
    }

    // MARK: Atomic store, failed start, leftovers (review I4, M4, M5, M10)

    private struct InjectedFailure: LocalizedError {
        var errorDescription: String? { "injected failure" }
    }

    func testStoreFailureKeepsTheAudioInStagingAndNamesThePath() async throws {
        let h = Harness(finalizeHook: { step in
            if step == .moveTrack("microphone.caf") { throw InjectedFailure() }
        })
        await startRecording(h)
        let staging = try XCTUnwrap(h.recorder.activeStagingDirectory)
        await h.recorder.stop()

        guard case .failed(let message) = h.recorder.state else {
            return XCTFail("expected .failed, got \(h.recorder.state)")
        }
        XCTAssertTrue(message.contains(staging.path), message)
        XCTAssertTrue(message.contains("microphone.caf"), "names the step: \(message)")
        XCTAssertFalse(message.contains(".."), "no double full stop: \(message)")
        XCTAssertFalse(h.recorder.isActive)

        // Nothing readers can see: no meeting folder, no listing entry.
        let store = MeetingStore(dataRoot: h.dataRoot)
        let list = try await store.list()
        XCTAssertTrue(list.meetings.isEmpty)
        XCTAssertTrue(list.diagnostics.isEmpty)
        // Both tracks are back in staging, the work area is gone.
        for name in ["system-audio.caf", "microphone.caf"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: staging.appending(path: name).path), name)
        }
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: h.dataRoot.path)
        XCTAssertEqual(rootEntries, ["meetings"])
        XCTAssertEqual(h.recorder.leftoverRecordings.map(\.standardizedFileURL), [staging.standardizedFileURL])
    }

    func testManifestListsOnlyTracksThatAreOnDisk() async throws {
        let h = Harness()
        await h.session.setDropMicrophone(true)
        await startRecording(h)
        await h.recorder.stop()
        guard case .completed(let meetingID) = h.recorder.state else {
            return XCTFail("expected .completed, got \(h.recorder.state)")
        }
        let manifest = try await MeetingStore(dataRoot: h.dataRoot).load(meetingID: meetingID.uuidString)
        XCTAssertEqual(manifest.audioTracks.map(\.relativePath), ["system-audio.caf"])
        let directory = h.recorder.meetingDirectory(for: meetingID)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appending(path: "microphone.caf").path))
    }

    func testFailedStartStopsTheSessionAndRemovesStaging() async throws {
        let h = Harness()
        await h.session.setFailOnStart(true)
        await h.recorder.initiateRecording(purpose: "Weekly")
        await h.recorder.confirmConsent(attested: true)

        guard case .failed(let message) = h.recorder.state else {
            return XCTFail("expected .failed, got \(h.recorder.state)")
        }
        XCTAssertTrue(message.contains("device unavailable"), message)
        XCTAssertFalse(message.contains(".."), "no double full stop: \(message)")
        XCTAssertFalse(h.recorder.isActive)
        let calls = await h.session.calls
        XCTAssertEqual(calls, ["start", "stop"], "the half-started session is stopped")
        let meetings = h.dataRoot.appending(path: "meetings", directoryHint: .isDirectory)
        let left = try FileManager.default.contentsOfDirectory(atPath: meetings.path)
        XCTAssertEqual(left, [], "the partial staging folder is gone")
        XCTAssertEqual(h.recorder.leftoverRecordings, [])
        XCTAssertNil(h.recorder.activeStagingDirectory)
    }

    func testMeetingsDirectoryIsPrivateBeforeTheCaptureStarts() async throws {
        let h = Harness()
        await startRecording(h)
        let meetings = h.dataRoot.appending(path: "meetings", directoryHint: .isDirectory)
        let attributes = try FileManager.default.attributesOfItem(atPath: meetings.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testLeftoversFromAnEarlierSessionAreFoundButNeverTouched() async throws {
        let h = Harness()
        let meetings = h.dataRoot.appending(path: "meetings", directoryHint: .isDirectory)
        let old = meetings.appending(
            path: ".recording-\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        let work = h.dataRoot.appending(
            path: ".finalize-\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        for directory in [old, work] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            FileManager.default.createFile(
                atPath: directory.appending(path: "system-audio.caf").path, contents: Data("a".utf8))
        }
        h.recorder.refreshOrphans()
        XCTAssertEqual(
            Set(h.recorder.leftoverRecordings.map(\.standardizedFileURL)),
            [old.standardizedFileURL, work.standardizedFileURL])

        // Starting and finishing a capture leaves them alone and does not list
        // its own staging folder.
        await startRecording(h)
        h.recorder.refreshOrphans()
        XCTAssertEqual(h.recorder.leftoverRecordings.count, 2)
        await h.recorder.stop()
        h.recorder.refreshOrphans()
        XCTAssertEqual(h.recorder.leftoverRecordings.count, 2)
        for directory in [old, work] {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: directory.appending(path: "system-audio.caf").path))
        }
    }

    /// Review M1: the elapsed time republishes the recorder every tick; the
    /// object the `App` scene observes must change only with `isActive`.
    ///
    /// No wall clock: the real timer is set so far out that it never fires, and the
    /// tick is called directly, three times. The earlier version needed three real
    /// 20 ms timer ticks inside a 400 ms sleep and failed under machine load.
    func testAppSceneActivityDoesNotChangeOnElapsedTicks() async throws {
        let h = Harness(tickInterval: 3600)
        let activity = RecordingActivity(recorder: h.recorder)
        XCTAssertFalse(activity.isActive)
        await startRecording(h)
        XCTAssertTrue(activity.isActive)

        var recorderChanges = 0
        var activityChanges = 0
        let a = h.recorder.objectWillChange.sink { recorderChanges += 1 }
        let b = activity.objectWillChange.sink { activityChanges += 1 }
        for second in 1...3 {
            h.clock.advance(1)
            h.recorder.updateElapsed()
            guard case .recording(let elapsed) = h.recorder.state else {
                return XCTFail("expected recording, got \(h.recorder.state)")
            }
            XCTAssertEqual(elapsed, TimeInterval(second), accuracy: 0.001)
        }
        XCTAssertEqual(recorderChanges, 3, "every tick republishes the recorder")
        XCTAssertEqual(activityChanges, 0, "but not the activity the scene observes")

        await h.recorder.pause()
        XCTAssertTrue(activity.isActive, "paused is still active")
        await h.recorder.resume()
        await h.recorder.stop()
        XCTAssertFalse(activity.isActive)
        withExtendedLifetime((a, b)) {}
    }

    func testFailureMessagesAreOneSentenceEach() {
        struct Plain: LocalizedError { var errorDescription: String? { "disk full" } }
        struct Dotted: LocalizedError { var errorDescription: String? { "disk full. " } }
        XCTAssertEqual(MeetingRecorder.describe(Plain()), "disk full.")
        XCTAssertEqual(MeetingRecorder.describe(Dotted()), "disk full.")
        XCTAssertEqual(MeetingRecorder.sentence("  "), "")
    }

    func testConsentStepCanShowThePurpose() async {
        let h = Harness()
        await h.recorder.initiateRecording(purpose: "Weekly sync")
        XCTAssertEqual(h.recorder.purpose, "Weekly sync")
    }

    // MARK: Small pure parts

    func testElapsedFormatting() {
        XCTAssertEqual(MeetingRecorder.formatElapsed(0), "00:00")
        XCTAssertEqual(MeetingRecorder.formatElapsed(65.9), "01:05")
        XCTAssertEqual(MeetingRecorder.formatElapsed(3600), "1:00:00")
        XCTAssertEqual(MeetingRecorder.formatElapsed(-4), "00:00")
    }

    func testFlowInProgressIsFalseOnlyBeforeThePurposeIsConfirmed() async {
        let h = Harness()
        XCTAssertFalse(h.recorder.isFlowInProgress)
        await h.recorder.initiateRecording(purpose: "Weekly")
        XCTAssertTrue(h.recorder.isFlowInProgress)
        h.recorder.cancelConsent()
        XCTAssertFalse(h.recorder.isFlowInProgress)
    }
}
