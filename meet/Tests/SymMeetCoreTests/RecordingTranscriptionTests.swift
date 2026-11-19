@preconcurrency import AVFoundation
import Foundation
import XCTest

@testable import SymMeetCore

/// `TranscriptionPipeline.transcribeRecording`: the in-process entry point for a
/// meeting that a live capture stored (tracks, no original asset, no job yet).
/// It drives the same job lifecycle, segment persistence and manifest
/// publication as `run`/`retry`, which is what `symmeet transcribe` uses for a
/// file; these tests pin that the artifacts are the same ones.
final class RecordingTranscriptionTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appending(
      path: "symmeet-recording-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: Fixtures

  /// Writes a mono 16 kHz CAF of `seconds` of silence, the format the capture produces.
  private func writeCAF(_ url: URL, seconds: Double) throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let frames = AVAudioFrameCount(seconds * 16_000)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
  }

  /// A stored live-capture meeting, as `MeetingRecorder` writes it: two tracks, no job.
  @discardableResult
  private func storeRecording(
    dataRoot: URL? = nil, systemOnly: Bool = false, noTracks: Bool = false
  ) async throws -> (id: UUID, system: UUID, microphone: UUID) {
    let dataRoot = dataRoot ?? root!
    let layout = ArtifactLayout(dataRoot: dataRoot)
    let id = UUID()
    let system = UUID()
    let microphone = UUID()
    let directory = layout.meetingDirectory(id.uuidString.lowercased())
    var tracks: [AudioTrack] = []
    if !noTracks {
      tracks.append(AudioTrack(trackID: system, kind: .system, relativePath: "system-audio.caf"))
      if !systemOnly {
        tracks.append(
          AudioTrack(trackID: microphone, kind: .microphone, relativePath: "microphone.caf"))
      }
    }
    let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    let manifest = MeetingManifest(
      meetingID: id, source: .liveCapture, createdAt: stamp, updatedAt: stamp,
      audioTracks: tracks,
      consent: ConsentState(status: .authorized, authorizedAt: stamp, expiresAt: stamp),
      retention: RetentionMetadata(policy: .keep))
    try await MeetingStore(dataRoot: dataRoot).create(manifest)
    for track in tracks {
      try writeCAF(directory.appending(path: track.relativePath), seconds: 1.5)
    }
    return (id, system, microphone)
  }

  // MARK: Tests

  func testTranscribesBothTracksAndCompletesTheJob() async throws {
    let recording = try await storeRecording()
    let engine = FakeTranscriptionEngine()
    let pipeline = TranscriptionPipeline(dataRoot: root)

    let outcome = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: engine, modelID: "tiny",
      modelVersion: "openai_whisper-tiny")

    XCTAssertEqual(outcome.status, .succeeded)
    XCTAssertEqual(outcome.segmentCount, 4, "two 1-second chunks per track")
    XCTAssertEqual(outcome.engineID, "fake")
    XCTAssertEqual(outcome.modelID, "tiny")

    let store = MeetingStore(dataRoot: root)
    let id = recording.id.uuidString.lowercased()
    let manifest = try await store.load(meetingID: id)
    XCTAssertEqual(manifest.job?.state, .completed)
    XCTAssertEqual(manifest.job?.engine?.modelID, "tiny")
    XCTAssertEqual(manifest.job?.engine?.modelVersion, "openai_whisper-tiny")
    XCTAssertEqual(manifest.source, .liveCapture, "the capture's manifest is kept, not replaced")
    XCTAssertEqual(manifest.audioTracks.count, 2)

    let segments = try await store.rawSegments(meetingID: id)
    XCTAssertEqual(segments.count, 4)
    XCTAssertEqual(Set(segments.map(\.trackID)), [recording.system, recording.microphone])
    for track in [recording.system, recording.microphone] {
      XCTAssertEqual(segments.filter { $0.trackID == track }.count, 2)
    }

    let job = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
    XCTAssertEqual(job.status, .succeeded)
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock, "the data-root lock is released")
  }

  func testProgressIsReportedAcrossBothTracksAndNeverGoesBackwards() async throws {
    let recording = try await storeRecording()
    let seen = ProgressLog()
    _ = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v", onProgress: { seen.add($0) })

    let values = seen.progressValues
    XCTAssertFalse(values.isEmpty)
    XCTAssertEqual(values, values.sorted(), "progress is monotonic over the two tracks")
    XCTAssertEqual(try XCTUnwrap(values.last), 1.0, accuracy: 0.0001)
    XCTAssertTrue(values.allSatisfy { $0 >= 0 && $0 <= 1 })
  }

  func testEngineFailureLeavesTheMeetingUnfinishedAndRetryable() async throws {
    let recording = try await storeRecording()
    let failing = FakeTranscriptionEngine()
    await failing.setOutcome(.fail)
    let pipeline = TranscriptionPipeline(dataRoot: root)

    do {
      _ = try await pipeline.transcribeRecording(
        meetingID: recording.id, engine: failing, modelID: "tiny", modelVersion: "v")
      XCTFail("expected the engine failure")
    } catch PipelineError.engineFailed {
    }

    let store = MeetingStore(dataRoot: root)
    let id = recording.id.uuidString.lowercased()
    let manifest = try await store.load(meetingID: id)
    XCTAssertNotEqual(
      manifest.job?.state, .completed, "a failed run must never look transcribed to a reader")
    let job = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
    XCTAssertEqual(job.status, .failed)
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock)

    // Try Again: a second call restarts the same job (attempt 2) and completes it.
    let outcome = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    XCTAssertEqual(outcome.status, .succeeded)
    XCTAssertEqual(outcome.attempt, 2)
    let segments = try await store.rawSegments(meetingID: id)
    XCTAssertEqual(segments.count, 4, "no duplicates from the failed attempt")
    let finished = try await store.load(meetingID: id)
    XCTAssertEqual(finished.job?.state, .completed)
  }

  func testCancellationLeavesNoCompletedJobAndCanBeRestarted() async throws {
    let recording = try await storeRecording()
    let engine = FakeTranscriptionEngine()
    await engine.pauseBeforeCompletion()
    let pipeline = TranscriptionPipeline(dataRoot: root)

    let task = Task {
      try await pipeline.transcribeRecording(
        meetingID: recording.id, engine: engine, modelID: "tiny", modelVersion: "v")
    }
    for await _ in engine.pausedSignal { break }
    await pipeline.requestCancellation()
    await engine.resume()
    let outcome = try await task.value

    XCTAssertTrue(outcome.status == .cancelled || outcome.status == .interrupted)
    let store = MeetingStore(dataRoot: root)
    let id = recording.id.uuidString.lowercased()
    let interrupted = try await store.load(meetingID: id)
    XCTAssertNotEqual(interrupted.job?.state, .completed)
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock)

    let again = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    XCTAssertEqual(again.status, .succeeded)
    let segments = try await store.rawSegments(meetingID: id)
    XCTAssertEqual(segments.count, 4)
  }

  /// Review I-1: a cancel that arrives while the run is still starting (manifest load, duration
  /// probe, lock) used to be reset by the run itself and the engine then ran to the end. The
  /// request is delivered before the first await here, the earliest moment there can be.
  func testACancelRequestedBeforeTheRunStartsIsHonoured() async throws {
    let recording = try await storeRecording()
    let engine = FakeTranscriptionEngine()
    let pipeline = TranscriptionPipeline(dataRoot: root)

    await pipeline.requestCancellation()
    let outcome = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: engine, modelID: "tiny", modelVersion: "v")

    XCTAssertTrue(
      outcome.status == .cancelled || outcome.status == .interrupted,
      "a cancel requested before the run started must not be dropped, got \(outcome.status)")
    XCTAssertEqual(outcome.segmentCount, 0, "no audio is transcribed after a stop request")

    let store = MeetingStore(dataRoot: root)
    let id = recording.id.uuidString.lowercased()
    let manifest = try await store.load(meetingID: id)
    XCTAssertNotEqual(manifest.job?.state, .completed, "a cancelled run never looks transcribed")
    let segments = try await store.rawSegments(meetingID: id)
    XCTAssertTrue(segments.isEmpty)
    let job = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
    XCTAssertEqual(job.status, .cancelled, "the job records a confirmed cancel, not a stuck state")
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock, "the data-root lock is released")

    // The request belongs to that run: the same instance can run again afterwards.
    let again = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    XCTAssertEqual(again.status, .succeeded)
    let finished = try await store.rawSegments(meetingID: id)
    XCTAssertEqual(finished.count, 4)
  }

  /// Re-review N-1: a stop that lands between the `preparing` and `transcribing` transitions
  /// moved the job to `cancelling`, and the pipeline's own next transition then threw
  /// `invalidTransition`, leaving the record `cancelling`. The stop is delivered from a hook that
  /// runs exactly there, so the window is hit on every run.
  func testACancelBetweenPreparingAndTranscribingEndsTheJobCancelled() async throws {
    try await assertACancelAt(.transcribing) { outcome, store, id in
      XCTAssertEqual(outcome.segmentCount, 0, "nothing reaches the engine after a stop")
      let segments = try await store.rawSegments(meetingID: id)
      XCTAssertTrue(segments.isEmpty)
    }
  }

  /// Same window one transition later: the stop arrives after the last track and before the
  /// `exporting` transition. The job ends cancelled and the meeting never looks transcribed.
  func testACancelBetweenTranscribingAndExportingEndsTheJobCancelled() async throws {
    try await assertACancelAt(.exporting) { _, _, _ in }
  }

  /// A stop that arrives once the result is being published is too late to win: the job must
  /// succeed (`cancelling` cannot become `succeeded`), the manifest and the job agree, and the
  /// request does not leak into the next run of the same instance.
  func testACancelWhilePublishingTheResultDoesNotCorruptTheJob() async throws {
    let recording = try await storeRecording()
    let pipeline = TranscriptionPipeline(dataRoot: root)
    await pipeline.setTransitionHook { point in
      if point == .succeeding { await pipeline.requestCancellation() }
    }

    let outcome = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")

    XCTAssertEqual(outcome.status, .succeeded)
    let job = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
    XCTAssertEqual(job.status, .succeeded)
    let manifest = try await MeetingStore(dataRoot: root).load(
      meetingID: recording.id.uuidString.lowercased())
    XCTAssertEqual(manifest.job?.state, .completed)
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock)
  }

  /// Runs `transcribeRecording` and delivers a stop right before `point`; the job must end
  /// `cancelled` (never `cancelling`), the lock must be free, the meeting must not look
  /// transcribed, and a later run on the same instance must succeed.
  private func assertACancelAt(
    _ point: TranscriptionPipeline.TransitionPoint,
    extra: (TranscriptionOutcome, MeetingStore, String) async throws -> Void
  ) async throws {
    let recording = try await storeRecording()
    let pipeline = TranscriptionPipeline(dataRoot: root)
    await pipeline.setTransitionHook { reached in
      if reached == point { await pipeline.requestCancellation() }
    }

    let outcome = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")

    XCTAssertEqual(outcome.status, .cancelled)
    let job = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
    XCTAssertEqual(job.status, .cancelled, "the record ends cancelled, not stuck in cancelling")
    let store = MeetingStore(dataRoot: root)
    let id = recording.id.uuidString.lowercased()
    let manifest = try await store.load(meetingID: id)
    XCTAssertNotEqual(manifest.job?.state, .completed)
    let lock = try await DataRootLock(dataRoot: root).currentOwner()
    XCTAssertNil(lock, "the data-root lock is released")
    try await extra(outcome, store, id)

    await pipeline.setTransitionHook(nil)
    let again = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    XCTAssertEqual(again.status, .succeeded)
    let segments = try await store.rawSegments(meetingID: id)
    XCTAssertEqual(segments.count, 4)
  }

  func testMeetingWithoutAudioTracksIsRefusedBeforeAnythingIsWritten() async throws {
    let recording = try await storeRecording(noTracks: true)
    do {
      _ = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
        meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
        modelVersion: "v")
      XCTFail("expected noAudioTracks")
    } catch PipelineError.noAudioTracks {
    }
    do {
      _ = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
      XCTFail("no job may be created for a meeting without audio")
    } catch JobError.notFound {
    }
  }

  func testAnAlreadyTranscribedMeetingIsNotRunAgain() async throws {
    let recording = try await storeRecording()
    let pipeline = TranscriptionPipeline(dataRoot: root)
    _ = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    do {
      _ = try await pipeline.transcribeRecording(
        meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
        modelVersion: "v")
      XCTFail("expected alreadyTranscribed")
    } catch PipelineError.alreadyTranscribed {
    }
  }

  func testALiveLockHolderRefusesTheRunAndLeavesNoJob() async throws {
    let recording = try await storeRecording()
    let other = DataRootLock(dataRoot: root)
    let handle = try await other.acquire()
    do {
      _ = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
        meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
        modelVersion: "v")
      XCTFail("expected lockHeld")
    } catch JobError.lockHeld {
    }
    try await other.release(handle)
    do {
      _ = try await JobCoordinator(dataRoot: root).load(meetingID: recording.id)
      XCTFail("a refused run leaves no job behind")
    } catch JobError.notFound {
    }
  }

  func testAnAbandonedActiveJobIsRestartedAfterRecovery() async throws {
    let recording = try await storeRecording()
    // Simulate a crash mid-run: a job left in `transcribing` with no live lock owner.
    let coordinator = JobCoordinator(dataRoot: root)
    _ = try await coordinator.enqueue(meetingID: recording.id)
    let handle = try await coordinator.lock.acquire(meetingID: recording.id)
    _ = try await coordinator.advance(meetingID: recording.id, to: .preparing, using: handle)
    _ = try await coordinator.advance(meetingID: recording.id, to: .transcribing, using: handle)
    try await coordinator.lock.release(handle)

    do {
      _ = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
        meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
        modelVersion: "v")
      XCTFail("an abandoned active job needs recovery first")
    } catch PipelineError.jobNotRestartable(let status) {
      XCTAssertEqual(status, .transcribing)
    }

    try await JobRecovery(dataRoot: root).recoverAbandonedJobs()
    let outcome = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    XCTAssertEqual(outcome.status, .succeeded)
  }

  /// The artifact contract: a recording processed here and a file processed by
  /// `symmeet transcribe` (`TranscriptionPipeline.run`) followed by the same
  /// `PostRecordingPipeline.run` that `symmeet process` calls produce the same
  /// bytes in `segments.raw.jsonl`, once the freshly minted UUIDs are replaced by
  /// their order of appearance, and the same pipeline state and job block.
  /// `pipeline_state.json` is compared as decoded data: it encodes a dictionary,
  /// whose key order differs from one encoding to the next (also between two
  /// `symmeet` runs), so its bytes are not stable by themselves.
  func testArtifactsMatchTheFilePathOfTheCLIByteForByte() async throws {
    // In-process path: a one-track recording.
    let recording = try await storeRecording(systemOnly: true)
    let pipeline = TranscriptionPipeline(dataRoot: root)
    _ = try await pipeline.transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "openai_whisper-tiny")
    _ = try await PostRecordingPipeline(dataRoot: root).run(meetingID: recording.id)

    // CLI path: the same audio as an imported file, in a second data root.
    let cliRoot = root.appending(path: "cli", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: cliRoot, withIntermediateDirectories: true)
    let source = root.appending(path: "same-audio.wav")
    try writeWAV(source, seconds: 1.5)
    let cli = TranscriptionPipeline(dataRoot: cliRoot)
    let outcome = try await cli.run(
      TranscriptionRequestOptions(
        sourceURL: source, title: nil, language: nil, modelID: "tiny",
        modelVersion: "openai_whisper-tiny", engineID: "fake"),
      engine: FakeTranscriptionEngine())
    _ = try await PostRecordingPipeline(dataRoot: cliRoot).run(meetingID: outcome.meetingID)

    let mine = ArtifactLayout(dataRoot: root).meetingDirectory(recording.id.uuidString.lowercased())
    let theirs = ArtifactLayout(dataRoot: cliRoot).meetingDirectory(
      outcome.meetingID.uuidString.lowercased())

    let name = ArtifactLayout.rawSegmentsFile
    let left = try normalized(String(contentsOf: mine.appending(path: name), encoding: .utf8))
    let right = try normalized(String(contentsOf: theirs.appending(path: name), encoding: .utf8))
    XCTAssertEqual(left, right, name)
    XCTAssertFalse(left.isEmpty)

    let myState = try await MeetingStore(dataRoot: root).pipelineState(
      meetingID: recording.id.uuidString.lowercased())
    let theirState = try await MeetingStore(dataRoot: cliRoot).pipelineState(
      meetingID: outcome.meetingID.uuidString.lowercased())
    XCTAssertEqual(myState?.phases, theirState?.phases)
    XCTAssertEqual(myState?.status(of: .transcription), .succeeded)

    // The same set of files, apart from the audio each path keeps for itself.
    func derived(_ directory: URL) throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter {
          !$0.hasSuffix(".caf") && !$0.hasSuffix(".wav") && $0 != "manifest.json"
            && $0 != "audio"
        }
        .sorted()
    }
    XCTAssertEqual(try derived(mine), try derived(theirs))

    let myJob = try await MeetingStore(dataRoot: root).load(
      meetingID: recording.id.uuidString.lowercased()
    ).job
    let theirJob = try await MeetingStore(dataRoot: cliRoot).load(
      meetingID: outcome.meetingID.uuidString.lowercased()
    ).job
    XCTAssertEqual(myJob?.state, theirJob?.state)
    XCTAssertEqual(myJob?.engine, theirJob?.engine)
  }

  func testWrittenArtifactsDecodeThroughTheContractTypes() async throws {
    let recording = try await storeRecording()
    _ = try await TranscriptionPipeline(dataRoot: root).transcribeRecording(
      meetingID: recording.id, engine: FakeTranscriptionEngine(), modelID: "tiny",
      modelVersion: "v")
    _ = try await PostRecordingPipeline(dataRoot: root).run(meetingID: recording.id)

    let id = recording.id.uuidString.lowercased()
    let directory = ArtifactLayout(dataRoot: root).meetingDirectory(id)
    let manifest = try ContractCodec.decoder().decode(
      MeetingManifest.self,
      from: Data(contentsOf: directory.appending(path: ArtifactLayout.manifestFile)))
    XCTAssertEqual(manifest.schemaVersion, 1)
    let stored = try await MeetingStore(dataRoot: root).pipelineState(meetingID: id)
    let state = try XCTUnwrap(stored)
    XCTAssertTrue(state.isReadyForReview)
    XCTAssertEqual(state.status(of: .transcription), .succeeded)
    XCTAssertEqual(state.status(of: .diarization), .skipped)
  }

  // MARK: Helpers

  private func writeWAV(_ url: URL, seconds: Double) throws {
    // A 16-bit PCM WAV written through AVAudioFile keeps the fixture free of
    // hand-written headers; the buffer is float32, the file's processing format.
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let frames = AVAudioFrameCount(seconds * 16_000)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 16_000,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    try file.write(from: buffer)
  }

  /// Replaces every UUID by the order of its first appearance, and drops date stamps.
  private func normalized(_ text: String) throws -> String {
    let pattern = try NSRegularExpression(
      pattern: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    var order: [String: Int] = [:]
    var result = text
    let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
    for match in matches {
      guard let range = Range(match.range, in: text) else { continue }
      let key = text[range].lowercased()
      if order[key] == nil { order[key] = order.count }
    }
    for (key, index) in order.sorted(by: { $0.value < $1.value }) {
      result = result.replacingOccurrences(
        of: key, with: "uuid-\(index)", options: .caseInsensitive)
    }
    return result
  }
}

/// Collects progress callbacks from the `@Sendable` closure.
private final class ProgressLog: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Double] = []

  func add(_ progress: PipelineProgress) {
    guard case .progress(let value) = progress else { return }
    lock.lock()
    values.append(value)
    lock.unlock()
  }

  var progressValues: [Double] {
    lock.lock()
    defer { lock.unlock() }
    return values
  }
}
