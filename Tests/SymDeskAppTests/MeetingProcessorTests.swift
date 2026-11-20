@preconcurrency import AVFoundation
import Combine
import SymMeetCore
import XCTest

@testable import SymDesk
// The fake fabricates the proof of a verification (VerifiedModelRecord has an internal initializer);
// it never reaches WhisperKitEngine. Production code builds the record only in ModelStore.
@testable import SymMeetCore

/// In-process transcription of stored recordings. Everything runs on fakes: a scripted
/// engine and a fake model backend. No model is downloaded, no network is used, nothing
/// opens the microphone.
@MainActor
final class MeetingProcessorTests: XCTestCase {
    // MARK: Fakes

    /// Counts calls; never touches the network. `installed` flips when `installModel` runs.
    private final class FakeBackend: RecordingTranscriptionBackend, @unchecked Sendable {
        struct InstallBoom: LocalizedError { var errorDescription: String? { "no connection" } }

        private let lock = NSLock()
        private var _installed: Bool
        private var _installCalls = 0
        private var _engineCalls = 0
        private var _presenceCalls = 0
        private var _verifyCalls = 0
        private var _engineRecords: [VerifiedModelRecord] = []
        private var _failInstall = false
        private var _verifies = true
        private var _installDelay: Duration = .zero
        let engine: ScriptedEngine

        init(installed: Bool, engine: ScriptedEngine = ScriptedEngine()) {
            _installed = installed
            self.engine = engine
        }

        var installCalls: Int { lock.withLock { _installCalls } }
        var engineCalls: Int { lock.withLock { _engineCalls } }
        /// Cheap checks (the Meetings screen, refresh) and full SHA-256 checks (job start).
        var presenceCalls: Int { lock.withLock { _presenceCalls } }
        var verifyCalls: Int { lock.withLock { _verifyCalls } }
        /// The records `makeEngine(verified:)` was given: the proof of the model check.
        var engineRecords: [VerifiedModelRecord] { lock.withLock { _engineRecords } }

        /// The record `ModelStore` returns for the `tiny` model, made once per fake by publishing and
        /// verifying a small payload in a scratch store. `VerifiedModelRecord` has a fileprivate
        /// initializer, so the fake cannot build one itself.
        private var _proof: VerifiedModelRecord?

        /// The fake's own proof, or `nil` before the first check or install.
        var proof: VerifiedModelRecord? { lock.withLock { _proof } }

        func proofRecord() async throws -> VerifiedModelRecord {
            if let proof { return proof }
            let root = FileManager.default.temporaryDirectory.appending(
                path: "proof-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ModelStore(root: root)
            let staging = try await store.prepareDownload(for: "tiny")
            let payload = staging.appending(path: "payload", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: payload.appending(path: "weights.bin"))
            let record = try await store.publish("tiny", from: staging)
            return lock.withLock {
                if _proof == nil { _proof = record }
                return _proof!
            }
        }
        func setFailInstall(_ value: Bool) { lock.withLock { _failInstall = value } }
        func setVerifies(_ value: Bool) { lock.withLock { _verifies = value } }
        func setInstallDelay(_ value: Duration) { lock.withLock { _installDelay = value } }

        let modelDownloadBytes: Int64? = 75_000_000

        func isModelPresent() async -> Bool {
            lock.withLock {
                _presenceCalls += 1
                return _installed
            }
        }

        func verifyModel() async -> VerifiedModelRecord? {
            let proceed = lock.withLock { () -> Bool in
                _verifyCalls += 1
                return _installed && _verifies
            }
            guard proceed else { return nil }
            return try? await proofRecord()
        }

        func installModel(progress: @escaping @Sendable (Double) -> Void) async throws -> VerifiedModelRecord {
            lock.withLock { _installCalls += 1 }
            progress(0.25)
            let delay = lock.withLock { _installDelay }
            if delay > .zero { try await Task.sleep(for: delay) }
            if lock.withLock({ _failInstall }) { throw InstallBoom() }
            progress(1)
            lock.withLock { _installed = true }
            return try await proofRecord()
        }

        func makeEngine(verified record: VerifiedModelRecord) async throws -> PreparedTranscriptionEngine {
            lock.withLock {
                _engineCalls += 1
                _engineRecords.append(record)
            }
            return PreparedTranscriptionEngine(
                engine: engine, modelID: "tiny", modelVersion: "openai_whisper-tiny")
        }
    }

    /// One segment per 1-second chunk. Can fail, or hold at the first chunk until released.
    private actor ScriptedEngine: TranscriptionEngine {
        struct Boom: LocalizedError { var errorDescription: String? { "the engine broke" } }

        nonisolated let engineID = "fake"
        nonisolated let capabilities = EngineCapabilities(
            languages: [], supportsAutoDetection: true, supportsWordTimestamps: false,
            supportsSegmentTimestamps: true, supportsStreaming: false, supportsDiarization: false,
            requiredArchitectures: ["arm64", "x86_64"])

        private var fail = false
        private var held = false
        private(set) var reachedHold = false

        func setFail(_ value: Bool) { fail = value }
        func hold() { held = true }
        func release() { held = false }

        func transcribe(
            _ request: TranscriptionRequest
        ) -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        continuation.yield(TranscriptionEvent(type: .phase, phase: .transcribing))
                        var count = 0
                        for try await chunk in request.audio {
                            try Task.checkCancellation()
                            if await self.shouldFail() { throw Boom() }
                            try await self.holdIfAsked()
                            count += 1
                            continuation.yield(
                                TranscriptionEvent(
                                    type: .finalizedSegment,
                                    segment: SegmentDraft(
                                        trackID: request.trackID, startMS: chunk.startMS,
                                        endMS: max(chunk.endMS, chunk.startMS + 1),
                                        text: "segment \(count)")))
                            continuation.yield(
                                TranscriptionEvent(
                                    type: .progress,
                                    progress: min(
                                        1, Double(chunk.endMS) / Double(max(1, request.sourceDurationMS)))))
                        }
                        continuation.yield(
                            TranscriptionEvent(
                                type: .completed,
                                completion: TranscriptionCompletion(
                                    segmentCount: count, language: "en",
                                    durationMS: request.sourceDurationMS)))
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.yield(TranscriptionEvent(type: .phase, phase: .cancelled))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private func shouldFail() -> Bool { fail }

        private func holdIfAsked() async throws {
            guard held else { return }
            reachedHold = true
            while held {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    // MARK: Fixtures

    private var dataRoot: URL!

    override func setUp() async throws {
        dataRoot = FileManager.default.temporaryDirectory.appending(
            path: "meeting-processor-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dataRoot)
    }

    private func writeCAF(_ url: URL, seconds: Double) throws {
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// A meeting as `MeetingRecorder` stores it: two tracks, `live_capture`, no job.
    @discardableResult
    private func storeRecording(
        source: SourceKind = .liveCapture, root: URL? = nil, createdAt: Date = Date()
    ) async throws -> UUID {
        let root = root ?? dataRoot!
        let id = UUID()
        let directory = ArtifactLayout(dataRoot: root).meetingDirectory(id.uuidString.lowercased())
        let tracks = [
            AudioTrack(trackID: UUID(), kind: .system, relativePath: "system-audio.caf"),
            AudioTrack(trackID: UUID(), kind: .microphone, relativePath: "microphone.caf"),
        ]
        let manifest = MeetingManifest(
            meetingID: id, source: source, createdAt: createdAt, updatedAt: createdAt,
            audioTracks: tracks,
            consent: ConsentState(status: .authorized, authorizedAt: createdAt, expiresAt: createdAt),
            retention: RetentionMetadata(policy: .keep))
        try await MeetingStore(dataRoot: root).create(manifest)
        for track in tracks { try writeCAF(directory.appending(path: track.relativePath), seconds: 1.5) }
        return id
    }

    private func completedIDs(root: URL? = nil) async throws -> Set<UUID> {
        let list = try await MeetingStore(dataRoot: root ?? dataRoot).list()
        return Set(list.meetings.filter { $0.job?.state == .completed }.map(\.meetingID))
    }

    private func makeProcessor(backend: FakeBackend) -> MeetingProcessor {
        MeetingProcessor(dataRoot: dataRoot, backend: backend)
    }

    private func waitUntil(
        _ condition: @MainActor () async -> Bool, timeout: Duration = .seconds(10),
        _ message: String = "condition", file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(message)", file: file, line: line)
    }

    // MARK: Automatic start

    func testAStoredRecordingIsTranscribedAutomaticallyWhenTheModelIsInstalled() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        let processor = makeProcessor(backend: backend)

        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()

        let completed = try await completedIDs()
        XCTAssertEqual(completed, [id])
        XCTAssertEqual(backend.installCalls, 0, "no download when the model is already there")
        XCTAssertEqual(backend.engineCalls, 1)
        XCTAssertEqual(processor.completedCount, 1)
        XCTAssertTrue(processor.pending.isEmpty)
        XCTAssertTrue(processor.failures.isEmpty)
        XCTAssertEqual(processor.activity, .idle)

        // The same post-recording pipeline `symmeet process` runs has written its state.
        let state = try await MeetingStore(dataRoot: dataRoot).pipelineState(
            meetingID: id.uuidString.lowercased())
        XCTAssertEqual(state?.status(of: .transcription), .succeeded)
        XCTAssertEqual(state?.status(of: .readyForReview), .succeeded)
    }

    func testAStoredRecordingWaitsForTranscribeWhenTheModelIsMissing() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: false)
        let processor = makeProcessor(backend: backend)

        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()

        XCTAssertEqual(processor.activity, .idle)
        XCTAssertEqual(processor.pending.map(\.id), [id], "the row shows the Transcribe action")
        XCTAssertEqual(processor.modelInstalled, false)
        XCTAssertEqual(backend.installCalls, 0, "no network access without a user action")
        XCTAssertEqual(backend.engineCalls, 0)
        let completed = try await completedIDs()
        XCTAssertTrue(completed.isEmpty)
    }

    func testRefreshAndLaunchNeverStartOrDownloadAnything() async throws {
        try await storeRecording()
        let backend = FakeBackend(installed: false)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()
        await processor.refresh()
        XCTAssertEqual(processor.activity, .idle)
        XCTAssertEqual(processor.pending.count, 1)
        XCTAssertEqual(backend.installCalls, 0)
        XCTAssertEqual(backend.engineCalls, 0)
    }

    func testAutomaticStartIsHeldBackWhileTheAppIsQuitting() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        let processor = makeProcessor(backend: backend)
        processor.holdAutoStart = true
        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()
        XCTAssertEqual(backend.engineCalls, 0)
        XCTAssertEqual(processor.pending.map(\.id), [id])
    }

    // MARK: User action

    func testPressingTranscribeDownloadsTheModelWithProgressThenProcesses() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: false)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        var seen: [MeetingProcessor.Activity] = []
        let subscription = processor.$activity.sink { seen.append($0) }
        defer { subscription.cancel() }

        processor.beginTranscription(id)
        await processor.waitUntilSettled()

        XCTAssertEqual(backend.installCalls, 1)
        XCTAssertTrue(
            seen.contains { if case .downloadingModel(id, _) = $0 { true } else { false } },
            "the download is visible")
        XCTAssertTrue(
            seen.contains { if case .running(id, _, _) = $0 { true } else { false } },
            "processing follows the download")
        let completed = try await completedIDs()
        XCTAssertEqual(completed, [id])
        XCTAssertEqual(processor.modelInstalled, true)
    }

    func testADownloadFailureShowsTheErrorAndLeavesTheRecordingUntouched() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: false)
        backend.setFailInstall(true)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        processor.beginTranscription(id)
        await processor.waitUntilSettled()

        XCTAssertEqual(processor.activity, .idle)
        XCTAssertEqual(processor.failures[id], "no connection.")
        XCTAssertEqual(processor.pending.map(\.id), [id])
        XCTAssertEqual(backend.engineCalls, 0)
        let jobs = try await JobCoordinator(dataRoot: dataRoot).list().jobs
        XCTAssertTrue(jobs.isEmpty, "no job record before there is a model")
    }

    func testCancellingTheDownloadReturnsToWaitingWithoutAnError() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: false)
        backend.setInstallDelay(.seconds(30))
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        processor.beginTranscription(id)
        await waitUntil({ if case .downloadingModel = processor.activity { true } else { false } }, "download")
        processor.cancelProcessing()
        await processor.waitUntilSettled()

        XCTAssertEqual(processor.activity, .idle)
        XCTAssertTrue(processor.failures.isEmpty, "a cancel is not an error")
        XCTAssertEqual(processor.pending.map(\.id), [id])
        XCTAssertEqual(backend.engineCalls, 0)
    }

    // MARK: Cancel, failure, retry

    func testCancelStopsTheJobAndLeavesTheRecordingWaiting() async throws {
        let id = try await storeRecording()
        let engine = ScriptedEngine()
        await engine.hold()
        let backend = FakeBackend(installed: true, engine: engine)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        processor.beginTranscription(id)
        await waitUntil({ await engine.reachedHold }, "the engine to start")
        processor.cancelProcessing()
        // Let the request reach the pipeline before the held engine is let go.
        try await Task.sleep(for: .milliseconds(150))
        await engine.release()
        await processor.waitUntilSettled()

        XCTAssertEqual(processor.activity, .idle)
        XCTAssertTrue(processor.failures.isEmpty, "a cancel is not an error")
        XCTAssertEqual(processor.pending.map(\.id), [id])
        XCTAssertEqual(processor.completedCount, 0)
        let completed = try await completedIDs()
        XCTAssertTrue(completed.isEmpty, "a cancelled job never looks transcribed")
        let lock = try await DataRootLock(dataRoot: dataRoot).currentOwner()
        XCTAssertNil(lock, "the data-root lock is released")

        // A cancelled job is not resumed by itself; the user presses Transcribe again.
        processor.beginTranscription(id)
        await processor.waitUntilSettled()
        let again = try await completedIDs()
        XCTAssertEqual(again, [id])
    }

    // MARK: Model checks (review M-4)

    /// The Meetings screen and every refresh only look for the model; the full SHA-256 check
    /// runs once per job, at its start, however often the screen refreshes before and after.
    func testTheModelIsVerifiedOncePerJobAndNeverByARefresh() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        let processor = makeProcessor(backend: backend)

        await processor.refresh()
        await processor.refresh()
        await processor.refresh()
        XCTAssertEqual(processor.modelInstalled, true)
        XCTAssertEqual(backend.verifyCalls, 0, "a refresh never hashes the model")
        XCTAssertEqual(backend.presenceCalls, 3)

        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()
        let completed = try await completedIDs()
        XCTAssertEqual(completed, [id])
        XCTAssertEqual(backend.verifyCalls, 1, "one verification for the whole job")
        XCTAssertEqual(backend.engineCalls, 1)

        await processor.refresh()
        XCTAssertEqual(backend.verifyCalls, 1, "the refresh after the job does not hash either")
    }

    func testAnAutomaticStartWithADamagedModelNeverDownloads() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        backend.setVerifies(false)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()
        XCTAssertEqual(processor.modelInstalled, true, "present, so the automatic start is tried")

        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()

        XCTAssertEqual(backend.verifyCalls, 1)
        XCTAssertEqual(backend.installCalls, 0, "only the user's Transcribe downloads")
        XCTAssertEqual(backend.engineCalls, 0)
        XCTAssertNotNil(processor.failures[id], "the row offers Try Again")
        XCTAssertFalse(processor.isBusy)
    }

    /// Re-review N-4: the row of a failed job offers Try Again, so the text must not talk about a
    /// missing model or a button that is not there. It says what happened (the model is damaged)
    /// and names the action the row offers, which downloads it again.
    func testADamagedModelFailureNamesTheButtonTheRowOffers() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        backend.setVerifies(false)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()
        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()

        let message = try XCTUnwrap(processor.failures[id])
        XCTAssertTrue(message.contains("Try Again"), message)
        XCTAssertFalse(message.contains("Transcribe"), message)
        XCTAssertFalse(message.contains("not installed"), message)
        XCTAssertTrue(message.contains("damaged or incomplete"), message)
        XCTAssertEqual(message.split(whereSeparator: { ".!?".contains($0) }).count, 2, message)

        // The button the text names is the user's own press: it downloads the model again.
        let model = PendingRecordingRowModel.make(
            recording: PendingRecording(id: id, recordedAt: Date()), activity: processor.activity,
            failure: processor.failures[id], modelInstalled: processor.modelInstalled,
            modelDownloadBytes: processor.modelDownloadBytes)
        XCTAssertEqual(model.action, .tryAgain)
        backend.setVerifies(true)
        processor.beginTranscription(id)
        await processor.waitUntilSettled()
        let completed = try await completedIDs()
        XCTAssertEqual(completed, [id])
    }

    /// Re-review N-3: the engine is built from the record that the model check (or the install)
    /// returned, never from a bare id.
    func testTheEngineIsBuiltFromTheVerifiedRecord() async throws {
        let id = try await storeRecording()
        let backend = FakeBackend(installed: true)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()
        processor.beginTranscription(id)
        await processor.waitUntilSettled()
        XCTAssertEqual(backend.engineRecords, [backend.proof].compactMap { $0 })
        XCTAssertEqual(backend.engineRecords.count, 1)
        XCTAssertEqual(backend.verifyCalls, 1)

        // A model that had to be downloaded: the install's own record is the proof.
        let second = try await storeRecording()
        let missing = FakeBackend(installed: false)
        let other = makeProcessor(backend: missing)
        await other.refresh()
        other.beginTranscription(second)
        await other.waitUntilSettled()
        XCTAssertEqual(missing.installCalls, 1)
        XCTAssertEqual(missing.engineRecords, [missing.proof].compactMap { $0 })
        XCTAssertEqual(missing.engineRecords.count, 1)
    }

    // MARK: A stop that lands while the job is starting (review I-1)

    /// Where, between "Transcribe was pressed" and "the engine is running", the stop arrives.
    private enum StopMoment: CustomStringConvertible {
        case yields(Int)
        case microseconds(Int)

        var description: String {
            switch self {
            case .yields(let count): "after \(count) yields"
            case .microseconds(let count): "after \(count) µs"
            }
        }

        func wait() async {
            switch self {
            case .yields(let count):
                for _ in 0..<count { await Task.yield() }
            case .microseconds(let count):
                if count > 0 { try? await Task.sleep(for: .microseconds(count)) }
            }
        }
    }

    private static let stopMoments: [StopMoment] =
        (0..<40).map { .yields($0) } + (1..<30).map { .microseconds($0 * 400) }

    /// The held engine only ends when the job is cancelled, so a stop that never reaches the
    /// pipeline leaves the job running: the test then times out instead of finishing. The
    /// stop is sent at many moments from "right now" (no sleep) to a few milliseconds in, across
    /// the manifest load, the duration probe, the lock and the first progress event.
    func testACancelRightAfterStartAlwaysEndsTheJob() async throws {
        let id = try await storeRecording()
        let engine = ScriptedEngine()
        await engine.hold()
        let backend = FakeBackend(installed: true, engine: engine)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        for moment in Self.stopMoments {
            processor.beginTranscription(id)
            await moment.wait()
            processor.cancelProcessing()

            let deadline = ContinuousClock.now + .seconds(5)
            while processor.isBusy, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let settled = !processor.isBusy
            if !settled {
                await engine.release()
                await processor.waitUntilSettled()
                await engine.hold()
            }
            XCTAssertTrue(settled, "the cancel was lost \(moment): the job kept running")
            if !settled { return }
            XCTAssertTrue(processor.failures.isEmpty, "a cancel is not an error (\(moment))")
            let completed = try await completedIDs()
            XCTAssertTrue(completed.isEmpty, "a cancelled job never looks transcribed (\(moment))")
            let lock = try await DataRootLock(dataRoot: dataRoot).currentOwner()
            XCTAssertNil(lock, "the data-root lock is released (\(moment))")
            try await assertTheJobEndedCancelled(id, moment: moment)
        }
    }

    /// The final job record, not only "the job ended" (re-review N-1): a stop that lands between
    /// two job transitions used to leave it `cancelling`. A stop that arrived before the pipeline
    /// created the job leaves none.
    private func assertTheJobEndedCancelled(
        _ id: UUID, moment: StopMoment, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        do {
            let job = try await JobCoordinator(dataRoot: dataRoot).load(meetingID: id)
            XCTAssertEqual(
                job.status, .cancelled, "the job record must end cancelled (\(moment))",
                file: file, line: line)
        } catch JobError.notFound {
        }
    }

    /// Quitting right after a job started: the quit stop is the same request, and the app must
    /// not run into its 30 s timeout.
    func testQuitRightAfterStartStopsTheJobWithoutWaitingForTheTimeout() async throws {
        let id = try await storeRecording()
        for moment in Self.stopMoments.prefix(40) {
            let engine = ScriptedEngine()
            await engine.hold()
            let processor = makeProcessor(backend: FakeBackend(installed: true, engine: engine))
            await processor.refresh()
            processor.beginTranscription(id)
            await moment.wait()

            let started = ContinuousClock.now
            let stopped = await processor.shutdownForQuit(timeout: 5)
            if !stopped {
                await engine.release()
                await processor.waitUntilSettled()
            }
            XCTAssertTrue(stopped, "the quit stop did not reach the pipeline \(moment)")
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
            let completed = try await completedIDs()
            XCTAssertTrue(completed.isEmpty, "a stopped job never looks transcribed (\(moment))")
            if !stopped { return }
            try await assertTheJobEndedCancelled(id, moment: moment)
        }
    }

    func testAFailureKeepsTheRecordingAndTryAgainCompletes() async throws {
        let id = try await storeRecording()
        let engine = ScriptedEngine()
        await engine.setFail(true)
        let backend = FakeBackend(installed: true, engine: engine)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        processor.beginTranscription(id)
        await processor.waitUntilSettled()

        XCTAssertEqual(processor.activity, .idle)
        let message = try XCTUnwrap(processor.failures[id])
        XCTAssertTrue(message.contains("the engine broke"), message)
        XCTAssertEqual(processor.pending.map(\.id), [id], "the recording is intact and listed")
        let completed = try await completedIDs()
        XCTAssertTrue(completed.isEmpty, "a half-processed recording is never listed")
        let directory = ArtifactLayout(dataRoot: dataRoot).meetingDirectory(id.uuidString.lowercased())
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "system-audio.caf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "microphone.caf").path))

        await engine.setFail(false)
        processor.beginTranscription(id)
        await processor.waitUntilSettled()

        XCTAssertNil(processor.failures[id], "Try Again clears the error")
        XCTAssertTrue(processor.pending.isEmpty)
        let done = try await completedIDs()
        XCTAssertEqual(done, [id])
        let segments = try await MeetingStore(dataRoot: dataRoot).rawSegments(
            meetingID: id.uuidString.lowercased())
        XCTAssertEqual(segments.count, 4, "no duplicates from the failed attempt")
    }

    func testOnlyOneJobRunsAtATime() async throws {
        let first = try await storeRecording(createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let second = try await storeRecording(createdAt: Date(timeIntervalSince1970: 1_800_000_100))
        let engine = ScriptedEngine()
        await engine.hold()
        let backend = FakeBackend(installed: true, engine: engine)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()

        processor.beginTranscription(first)
        await waitUntil({ await engine.reachedHold }, "the first job to run")
        processor.beginTranscription(second)
        XCTAssertEqual(processor.activity.meetingID, first, "the second press is ignored while busy")
        XCTAssertEqual(backend.engineCalls, 1)

        await engine.release()
        await processor.waitUntilSettled()
        XCTAssertEqual(processor.pending.map(\.id), [second], "the second recording still waits")
        let completed = try await completedIDs()
        XCTAssertEqual(completed, [first])
    }

    // MARK: Store listing

    func testOnlyLiveRecordingsWithoutATranscriptAreListed() async throws {
        let waiting = try await storeRecording(createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let newer = try await storeRecording(createdAt: Date(timeIntervalSince1970: 1_800_001_000))
        _ = try await storeRecording(source: .imported)
        let done = try await storeRecording()
        let backend = FakeBackend(installed: true)
        let processor = makeProcessor(backend: backend)
        processor.beginTranscription(done)
        await processor.waitUntilSettled()

        await processor.refresh()
        XCTAssertEqual(processor.pending.map(\.id), [newer, waiting], "newest first, no imported or finished")
    }

    func testAnUnreadableStoreIsReportedNotShownAsEmpty() async throws {
        let blocker = dataRoot.appending(path: "meetings")
        FileManager.default.createFile(atPath: blocker.path, contents: Data("x".utf8))
        let processor = makeProcessor(backend: FakeBackend(installed: true))
        await processor.refresh()
        XCTAssertNotNil(processor.storeError)
        XCTAssertTrue(processor.pending.isEmpty)
    }

    // MARK: Quit

    func testShutdownForQuitCancelsTheRunningJobAndBlocksNewStarts() async throws {
        let id = try await storeRecording()
        let engine = ScriptedEngine()
        await engine.hold()
        let backend = FakeBackend(installed: true, engine: engine)
        let processor = makeProcessor(backend: backend)
        await processor.refresh()
        processor.beginTranscription(id)
        await waitUntil({ await engine.reachedHold }, "the engine to start")
        XCTAssertTrue(processor.isBusy)

        let stopped = await processor.shutdownForQuit(timeout: 10)
        XCTAssertTrue(stopped)
        XCTAssertFalse(processor.isBusy)
        let completed = try await completedIDs()
        XCTAssertTrue(completed.isEmpty)
        let lock = try await DataRootLock(dataRoot: dataRoot).currentOwner()
        XCTAssertNil(lock)

        processor.beginTranscription(id)
        processor.handleStoredRecording(id)
        await processor.waitUntilSettled()
        XCTAssertFalse(processor.isBusy, "nothing starts once the app is quitting")
        XCTAssertEqual(backend.engineCalls, 1)
    }

    func testQuittingWithNothingRunningNeedsNoWait() async {
        let processor = makeProcessor(backend: FakeBackend(installed: true))
        let stopped = await processor.shutdownForQuit(timeout: 1)
        XCTAssertTrue(stopped)
    }

    // MARK: Row presentation

    func testRowPresentationForEachState() {
        let id = UUID()
        let other = UUID()
        let recording = PendingRecording(id: id, recordedAt: Date(timeIntervalSince1970: 1_800_000_000))
        func row(
            _ activity: MeetingProcessor.Activity = .idle, failure: String? = nil,
            installed: Bool? = true
        ) -> PendingRecordingRowModel {
            PendingRecordingRowModel.make(
                recording: recording, activity: activity, failure: failure,
                modelInstalled: installed, modelDownloadBytes: 75_000_000)
        }

        XCTAssertEqual(row().caption, "Not transcribed yet.")
        XCTAssertEqual(row().action, .transcribe)
        XCTAssertTrue(row().actionEnabled)
        XCTAssertEqual(row(installed: nil).caption, "Not transcribed yet.")

        let missing = row(installed: false)
        XCTAssertEqual(
            missing.caption,
            "Needs the speech model (about 75 MB). It is downloaded when you press Transcribe.")
        XCTAssertEqual(missing.action, .transcribe)

        let busy = row(.running(other, .transcribing, fraction: 0.5))
        XCTAssertEqual(busy.caption, "Another recording is being transcribed.")
        XCTAssertEqual(busy.action, .transcribe)
        XCTAssertFalse(busy.actionEnabled)
        XCTAssertFalse(row(.downloadingModel(other, fraction: nil)).actionEnabled)

        let downloading = row(.downloadingModel(id, fraction: 0.4), installed: false)
        XCTAssertEqual(downloading.caption, "Downloading the speech model… 40 %")
        XCTAssertEqual(downloading.fraction, 0.4)
        XCTAssertEqual(downloading.action, .cancel)

        XCTAssertEqual(row(.running(id, .preparing, fraction: nil)).caption, "Preparing…")
        XCTAssertNil(row(.running(id, .preparing, fraction: nil)).fraction)
        let running = row(.running(id, .transcribing, fraction: 0.42))
        XCTAssertEqual(running.caption, "Transcribing… 42 %")
        XCTAssertEqual(running.fraction, 0.42)
        XCTAssertEqual(running.action, .cancel)
        XCTAssertEqual(row(.running(id, .finishing, fraction: 1)).caption, "Saving… 100 %")

        let stopping = row(.stopping(id))
        XCTAssertEqual(stopping.caption, "Stopping…")
        XCTAssertEqual(stopping.action, .none)

        let failed = row(failure: "the engine broke.")
        XCTAssertEqual(failed.errorTitle, "Transcription Failed")
        XCTAssertEqual(failed.errorMessage, "the engine broke.")
        XCTAssertEqual(failed.caption, "The recording is still on this Mac.")
        XCTAssertEqual(failed.action, .tryAgain)
        XCTAssertTrue(failed.actionEnabled)
        XCTAssertFalse(
            row(.running(other, .transcribing, fraction: nil), failure: "x.").actionEnabled,
            "Try Again waits for the running job")
    }

    // MARK: VoiceOver labels (review M-3)

    func testEveryRowActionHasItsOwnVoiceOverLabel() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.addingTimeInterval(3 * 3_600)
        var labels: [String] = []
        for date in [first, second] {
            for action: PendingRecordingRowModel.Action in [.transcribe, .tryAgain, .cancel] {
                let label = PendingRecordingRowModel.actionAccessibilityLabel(
                    for: action, recordedAt: date)
                labels.append(label ?? "")
                XCTAssertTrue(
                    (label ?? "").contains(date.formatted(date: .abbreviated, time: .shortened)),
                    "names the recording the way the row's title does")
            }
        }
        XCTAssertEqual(Set(labels).count, labels.count, "no two buttons read the same: \(labels)")
        XCTAssertFalse(labels.contains("Transcribe"))
        XCTAssertFalse(labels.contains("Cancel"))
        XCTAssertNil(PendingRecordingRowModel.actionAccessibilityLabel(for: .none, recordedAt: first))
    }

    // MARK: Interop fixture

    /// Writes the data roots the Rust interop check reads. Skipped unless the harness sets
    /// `D3C_INTEROP_ROOT` (a directory outside the repository).
    func testWritesTheDataRootsForTheRustInteropCheck() async throws {
        guard let path = ProcessInfo.processInfo.environment["D3C_INTEROP_ROOT"] else {
            throw XCTSkip("D3C_INTEROP_ROOT is not set")
        }
        let base = URL(fileURLWithPath: path, isDirectory: true)
        let before = base.appending(path: "before/symmeet", directoryHint: .isDirectory)
        let after = base.appending(path: "after/symmeet", directoryHint: .isDirectory)
        for url in [before, after] {
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        // `before`: one stored recording, nothing processed.
        let waiting = try await storeRecording(root: before)
        // `after`: the same recording (copied byte for byte) once it has been processed, plus
        // one whose engine failed and one that was cancelled.
        try MeetingFinalizer.prepareMeetingsDirectory(dataRoot: after)
        let name = waiting.uuidString.lowercased()
        try FileManager.default.copyItem(
            at: before.appending(path: "meetings/\(name)"),
            to: after.appending(path: "meetings/\(name)"))
        let failed = try await storeRecording(root: after)
        let cancelled = try await storeRecording(root: after)

        func run(_ id: UUID, engine: ScriptedEngine) async throws {
            let processor = MeetingProcessor(
                dataRoot: after, backend: FakeBackend(installed: true, engine: engine))
            await processor.refresh()
            processor.beginTranscription(id)
            await waitUntil({ await engine.reachedHold || !processor.isBusy }, "the job")
            if await engine.reachedHold {
                processor.cancelProcessing()
                try await Task.sleep(for: .milliseconds(150))
                await engine.release()
            }
            await processor.waitUntilSettled()
        }
        try await run(waiting, engine: ScriptedEngine())
        let failing = ScriptedEngine()
        await failing.setFail(true)
        try await run(failed, engine: failing)
        let holding = ScriptedEngine()
        await holding.hold()
        try await run(cancelled, engine: holding)

        let summary = [
            "waiting": waiting.uuidString.lowercased(),
            "failed": failed.uuidString.lowercased(),
            "cancelled": cancelled.uuidString.lowercased(),
        ]
        try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
            .write(to: base.appending(path: "ids.json"))
    }
}
