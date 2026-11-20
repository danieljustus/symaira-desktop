import Foundation
import SymMeetCore
import WhisperKit
import XCTest

@testable import SymMeetWhisperKit
// Fabricates VerifiedModelRecords for the refusal tests (the initializer is internal to SymMeetCore).
@testable import SymMeetCore

/// A stub upstream transcriber that records the mapped request and returns a
/// canned result, so the adapter's request mapping and event shaping can be
/// tested without a model.
private actor StubTranscriber: WhisperKitTranscribing {
  private var receivedAudio: [Float] = []
  private var receivedOptions: DecodingOptions?
  private var result: [TranscriptionResult]
  private var error: Error?

  init(result: [TranscriptionResult] = [], error: Error? = nil) {
    self.result = result
    self.error = error
  }

  func transcribe(
    audioArray: [Float],
    decodeOptions: DecodingOptions,
    segmentCallback: @escaping @Sendable ([TranscriptionSegment]) -> Void
  ) async throws -> [TranscriptionResult] {
    receivedAudio = audioArray
    receivedOptions = decodeOptions
    if let error { throw error }
    // Emit the canned segments through the callback, as the real pipeline does.
    let segments = result.flatMap { $0.segments }
    if !segments.isEmpty {
      segmentCallback(segments)
    }
    return result
  }

  func capturedAudio() -> [Float] { receivedAudio }
  func capturedOptions() -> DecodingOptions? { receivedOptions }
}

private func makeRequest(
  samples: [Float] = [0.1, 0.2, 0.3],
  language: String? = "en",
  sourceDurationMS: Int = 1_000,
  chunkCount: Int = 1
) -> TranscriptionRequest {
  let stream = AsyncThrowingStream<AudioSampleChunk, Error> { continuation in
    for index in 0..<chunkCount {
      continuation.yield(
        AudioSampleChunk(
          samples: samples,
          startMS: index * 500,
          endMS: index * 500 + 500
        )
      )
    }
    continuation.finish()
  }
  return TranscriptionRequest(
    audio: stream,
    trackID: UUID(),
    modelID: "tiny",
    language: language,
    sourceDurationMS: sourceDurationMS
  )
}

private func makeResult(segments: [TranscriptionSegment], language: String = "en")
  -> TranscriptionResult
{
  TranscriptionResult(
    text: segments.map(\.text).joined(separator: " "),
    segments: segments,
    language: language,
    timings: TranscriptionTimings()
  )
}

final class WhisperKitEngineTests: XCTestCase {

  func testRequestMappingAggregatesChunksAndPassesLanguage() async throws {
    let transcriber = StubTranscriber(
      result: [makeResult(segments: [TranscriptionSegment(text: "hello")])])
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    let request = makeRequest(
      samples: [0.1, 0.2],
      language: "de",
      sourceDurationMS: 2_000,
      chunkCount: 2
    )
    var events: [TranscriptionEvent] = []
    for try await event in await engine.transcribe(request) {
      events.append(event)
    }

    // All samples across chunks are aggregated in order.
    let capturedAudio = await transcriber.capturedAudio()
    let capturedOptions = await transcriber.capturedOptions()
    let options = try XCTUnwrap(capturedOptions)
    XCTAssertEqual(capturedAudio, [0.1, 0.2, 0.1, 0.2])
    XCTAssertEqual(options.language, "de")
    XCTAssertFalse(options.detectLanguage)
    XCTAssertTrue(options.wordTimestamps)
    XCTAssertFalse(options.verbose)

    // Phase sequence: preparing → transcribing, then a .completed event.
    let phases = events.compactMap(\.phase)
    XCTAssertEqual(phases, [.preparing, .transcribing])
    XCTAssertEqual(events.last?.type, .completed)
    let completion = try XCTUnwrap(events.last?.completion)
    XCTAssertEqual(completion.segmentCount, 1)
    XCTAssertEqual(completion.language, "en")
    XCTAssertEqual(completion.durationMS, 2_000)
    let checkpoint = try XCTUnwrap(events.first(where: { $0.checkpoint != nil })?.checkpoint)
    XCTAssertEqual(checkpoint.engineID, "whisperkit")
    XCTAssertEqual(checkpoint.modelID, "tiny")
    XCTAssertEqual(checkpoint.completedSourceTimeMS, 2_000)
  }

  func testNilLanguageEnablesAutoDetection() async throws {
    let transcriber = StubTranscriber(
      result: [makeResult(segments: [TranscriptionSegment(text: "hi")])])
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    _ = try await collect(await engine.transcribe(makeRequest(language: nil)))

    let capturedOptions = await transcriber.capturedOptions()
    let options = try XCTUnwrap(capturedOptions)
    XCTAssertNil(options.language)
    XCTAssertTrue(options.detectLanguage)
  }

  func testSegmentCallbackShapesFinalizedSegmentsAndProgress() async throws {
    let transcriber = StubTranscriber(
      result: [
        makeResult(
          segments: [
            TranscriptionSegment(id: 0, start: 0.0, end: 1.5, text: " first "),
            TranscriptionSegment(id: 1, start: 1.5, end: 3.0, text: "second"),
          ])
      ])
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    let events = try await collect(
      await engine.transcribe(makeRequest(sourceDurationMS: 3_000)))

    let segments = events.compactMap(\.segment)
    XCTAssertEqual(segments.count, 2)
    XCTAssertEqual(segments[0].startMS, 0)
    XCTAssertEqual(segments[0].endMS, 1_500)
    XCTAssertEqual(segments[0].text, "first")  // trimmed
    XCTAssertEqual(segments[1].startMS, 1_500)
    XCTAssertEqual(segments[1].endMS, 3_000)

    // Progress events are clamped to [0, 1].
    let progress = events.compactMap(\.progress)
    XCTAssertEqual(progress, [0.5, 1.0])
  }

  func testEmptyAudioThrowsEmptyAudio() async {
    let transcriber = StubTranscriber(result: [])
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    let request = TranscriptionRequest(
      audio: AsyncThrowingStream { $0.finish() },
      trackID: UUID(),
      modelID: "tiny",
      language: nil,
      sourceDurationMS: 0
    )

    do {
      _ = try await collect(await engine.transcribe(request))
      XCTFail("Expected emptyAudio error")
    } catch let error as WhisperKitEngineError {
      XCTAssertEqual(error, .emptyAudio)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }

  func testEmptyResultsThrowTranscriptionFailed() async {
    let transcriber = StubTranscriber(result: [])
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    do {
      _ = try await collect(await engine.transcribe(makeRequest()))
      XCTFail("Expected transcriptionFailed error")
    } catch let error as WhisperKitEngineError {
      XCTAssertEqual(error, .transcriptionFailed)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }

  func testUpstreamErrorIsWrappedAsTranscriptionFailed() async {
    struct UpstreamError: Error {}
    let transcriber = StubTranscriber(error: UpstreamError())
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    do {
      _ = try await collect(await engine.transcribe(makeRequest()))
      XCTFail("Expected transcriptionFailed error")
    } catch let error as WhisperKitEngineError {
      XCTAssertEqual(error, .transcriptionFailed)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }

  func testCancellationEmitsCancelledPhase() async throws {
    let transcriber = StubTranscriber(error: CancellationError())
    let engine = WhisperKitEngine(modelID: "tiny", transcriber: transcriber)

    let events = try await collect(await engine.transcribe(makeRequest()))
    let phases = events.compactMap(\.phase)
    XCTAssertEqual(phases.last, .cancelled)
  }

  // MARK: - Helpers

  private func collect(
    _ stream: AsyncThrowingStream<TranscriptionEvent, Error>
  ) async throws -> [TranscriptionEvent] {
    var events: [TranscriptionEvent] = []
    for try await event in stream {
      events.append(event)
    }
    return events
  }
}

/// Re-review N-3: the engine that skips the payload hash takes a `VerifiedModelRecord`, which only
/// `ModelStore.verify` creates. The initializer is fileprivate to ModelStore.swift, so a test cannot
/// fabricate a record either: the refusal tests publish a real model into a store and verify it. They
/// are refused before any model is loaded, so nothing is downloaded or read.
final class WhisperKitEngineVerifiedInitTests: XCTestCase {
  private var tiny: ModelDescriptor { ModelCatalog.beta.descriptor(for: "tiny")! }

  private func emptyStore(root: URL, catalog: ModelCatalog = .beta) -> ModelStore {
    ModelStore(root: root, catalog: catalog)
  }

  /// A real record of `descriptor`: published under a fresh root into a store whose catalog holds
  /// only that descriptor, then verified there. The root is removed afterwards; the engine refuses
  /// before it reads anything, and the root is compared as a path only.
  private func publishedRecord(_ descriptor: ModelDescriptor) async throws -> VerifiedModelRecord {
    let root = FileManager.default.temporaryDirectory.appending(
      path: "refusal-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ModelStore(root: root, catalog: ModelCatalog(descriptors: [descriptor]))
    let staging = try await store.prepareDownload(for: descriptor.id)
    let folder = staging.appending(path: "payload", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("weights".utf8).write(to: folder.appending(path: "weights.bin"))
    return try await store.publish(descriptor.id, from: staging)
  }

  /// A record whose descriptor differs from the catalog's: the engine would load other files.
  func testARecordWhoseDescriptorIsNotTheCatalogsIsRefused() async {
    let base = tiny
    let altered = ModelDescriptor(
      id: base.id, engineID: base.engineID, displayName: base.displayName, source: base.source,
      license: base.license, expectedSizeBytes: base.expectedSizeBytes,
      expectedSHA256: base.expectedSHA256, upstreamRevision: "some-other-revision",
      supportedArchitectures: base.supportedArchitectures)
    do {
      let record = try await publishedRecord(altered)
      _ = try await WhisperKitEngine(
        verified: record, modelStore: emptyStore(root: record.root))
      XCTFail("a descriptor that differs from the catalog must not load")
    } catch WhisperKitEngineError.modelUnavailable {
    } catch {
      XCTFail("expected modelUnavailable, got \(error)")
    }
  }

  /// A descriptor the catalog does not know at all.
  func testARecordOfAModelNotInTheCatalogIsRefused() async {
    let base = tiny
    let unknown = ModelDescriptor(
      id: "not-a-model", engineID: base.engineID, displayName: base.displayName, source: base.source,
      license: base.license, expectedSizeBytes: base.expectedSizeBytes,
      expectedSHA256: base.expectedSHA256, upstreamRevision: base.upstreamRevision,
      supportedArchitectures: base.supportedArchitectures)
    do {
      let record = try await publishedRecord(unknown)
      _ = try await WhisperKitEngine(
        verified: record, modelStore: emptyStore(root: record.root))
      XCTFail("a model the catalog does not know must not load")
    } catch WhisperKitEngineError.modelUnavailable {
    } catch {
      XCTFail("expected modelUnavailable, got \(error)")
    }
  }

  /// A catalog entry of another engine: the descriptor matches the catalog, the engine check refuses it.
  func testARecordOfAnotherEngineIsRefused() async {
    let parakeet = ModelDescriptor(
      id: "tiny", engineID: "parakeet", displayName: "Tiny", source: "test", license: "MIT",
      expectedSizeBytes: 1, upstreamRevision: "parakeet-tiny", supportedArchitectures: ["arm64"])
    do {
      let record = try await publishedRecord(parakeet)
      _ = try await WhisperKitEngine(
        verified: record,
        modelStore: emptyStore(root: record.root, catalog: ModelCatalog(descriptors: [parakeet])))
      XCTFail("a model of another engine must not load")
    } catch WhisperKitEngineError.unsupportedModel {
    } catch {
      XCTFail("expected unsupportedModel, got \(error)")
    }
  }
}

/// Records the store root each load was asked to read. Stands in for WhisperKit, so no model loads.
private actor LoadRecorder {
  private(set) var folders: [URL] = []

  func load(_ descriptor: ModelDescriptor, _ root: URL) -> any WhisperKitTranscribing {
    folders.append(root)
    return StubTranscriber()
  }
}

/// Re-review R-2: the verified record names the store root whose payload was hashed, and the
/// engine loads only from that root. A record from store A must not load store B's unhashed files.
final class WhisperKitEngineRootBindingTests: XCTestCase {
  private var base: URL!

  override func setUpWithError() throws {
    base = FileManager.default.temporaryDirectory.appending(
      path: "root-binding-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: base)
  }

  /// Publishes a `tiny` model with the given payload bytes into `store` and returns its record.
  private func installTiny(into store: ModelStore, payload: String) async throws -> VerifiedModelRecord {
    let staging = try await store.prepareDownload(for: "tiny")
    let folder = staging.appending(path: "payload", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(payload.utf8).write(to: folder.appending(path: "weights.bin"))
    return try await store.publish("tiny", from: staging)
  }

  func testARecordFromAnotherStoreRootIsRefusedBeforeAnyLoad() async throws {
    let storeA = ModelStore(root: base.appending(path: "a"))
    let storeB = ModelStore(root: base.appending(path: "b"))
    let record = try await installTiny(into: storeA, payload: "weights-a")
    _ = try await installTiny(into: storeB, payload: "weights-b")
    let recorder = LoadRecorder()
    let loader: WhisperKitEngine.TranscriberLoader = { descriptor, root in
      await recorder.load(descriptor, root)
    }
    do {
      _ = try await WhisperKitEngine(verified: record, modelStore: storeB, load: loader)
      XCTFail("a record that hashed store A must not load from store B")
    } catch WhisperKitEngineError.modelUnavailable {
    } catch {
      XCTFail("expected modelUnavailable, got \(error)")
    }
    let loaded = await recorder.folders
    XCTAssertEqual(loaded, [], "nothing is loaded from a root the record did not hash")
  }

  func testARecordLoadsFromTheRootThatHashedIt() async throws {
    let store = ModelStore(root: base.appending(path: "a"))
    let record = try await installTiny(into: store, payload: "weights-a")
    let recorder = LoadRecorder()
    let loader: WhisperKitEngine.TranscriberLoader = { descriptor, root in
      await recorder.load(descriptor, root)
    }
    _ = try await WhisperKitEngine(verified: record, modelStore: store, load: loader)
    let loaded = await recorder.folders.map { $0.standardizedFileURL.path }
    let expected = await store.root.standardizedFileURL.path
    XCTAssertEqual(loaded, [expected], "the load reads the root the record hashed")
  }
}
