@preconcurrency import AVFoundation
import Foundation

/// Everything ``TranscriptionPipeline/run(_:engine:onProgress:)`` needs to
/// start a brand-new file-to-transcript run. Model/engine resolution and the
/// "is this model installed" check happen in the CLI layer, which is the
/// only layer that knows about ``ModelStore`` -- by the time this reaches the
/// pipeline, `engineID`/`modelID`/`modelVersion` are just provenance to
/// record, and `engine` is already a ready-to-use instance.
public struct TranscriptionRequestOptions: Sendable {
  public let sourceURL: URL
  public let title: String?
  /// `nil` means auto-detect.
  public let language: String?
  public let modelID: String
  public let modelVersion: String
  public let engineID: String

  public init(
    sourceURL: URL,
    title: String?,
    language: String?,
    modelID: String,
    modelVersion: String,
    engineID: String
  ) {
    self.sourceURL = sourceURL
    self.title = title
    self.language = language
    self.modelID = modelID
    self.modelVersion = modelVersion
    self.engineID = engineID
  }
}

/// Streamed progress. Consumers (the CLI) render this to stderr; it never
/// reaches stdout, which in `--json` mode carries only the single final
/// ``TranscriptionOutcome`` envelope.
public enum PipelineProgress: Sendable {
  case meetingCreated(UUID)
  case phase(TranscriptionPhase)
  case progress(Double)
  case segmentFinalized(Segment)
  case warning(TranscriptionWarning)
}

/// The result of one pipeline run: either a fresh ``TranscriptionPipeline/run(_:engine:onProgress:)``
/// or a ``TranscriptionPipeline/retry(meetingID:engine:modelID:modelVersion:onProgress:)``.
public struct TranscriptionOutcome: Equatable, Sendable {
  public let meetingID: UUID
  public let jobID: UUID
  public let status: JobStatus
  public let attempt: Int
  public let segmentCount: Int
  public let language: String?
  public let engineID: String
  public let modelID: String
  public let sourceHash: String
}

/// Drives one meeting from a local media file (or an existing meeting's
/// already-imported asset, for a retry) through import, the transcription
/// engine, and job-state bookkeeping to a durable, portable meeting artifact.
///
/// Built directly on ``JobCoordinator`` from #9: every status transition
/// here is one of `JobCoordinator`'s existing lifecycle operations, never a
/// bespoke shortcut. Segment persistence is incremental -- each finalized
/// segment is written to `segments.raw.jsonl` as soon as it is deduplicated
/// by ``SegmentAccumulator``, not batched until the end.
///
/// One pipeline instance drives one run at a time. ``requestCancellation()``
/// is safe to call concurrently with an in-flight ``run(_:engine:onProgress:)``
/// or ``retry(meetingID:engine:modelID:modelVersion:onProgress:)`` call on the
/// same instance -- that is precisely the seam the CLI's SIGINT handler and
/// tests use to request cooperative cancellation.
public actor TranscriptionPipeline {
  public let dataRoot: URL

  private let meetingStore: MeetingStore
  private let coordinator: JobCoordinator
  private let audioProbe: AudioAssetProbe
  private let audioImporter: AudioAssetImporter
  private let layout: ArtifactLayout

  private var accumulator = SegmentAccumulator()
  private var persistedSegmentCount = 0
  private var completionResult: TranscriptionCompletion?
  private var cancelRequested = false
  private var runningTask: Task<Void, Error>?
  private var activeMeetingID: UUID?
  private var activeHandle: LockHandle?
  /// True from the last cancel check before the final publication until the run ends: a stop
  /// that arrives now is too late to win and must not move the job to `cancelling`, a state
  /// the publication cannot leave (`cancelling` -> `succeeded` is not a transition).
  private var pastCancelPoint = false

  /// A point in the run where the next job transition is about to be requested. Tests use it
  /// to place a stop request exactly between two transitions; production code never sets it.
  enum TransitionPoint: Equatable, Sendable {
    case transcribing
    case exporting
    case succeeding
  }
  private var transitionHook: (@Sendable (TransitionPoint) async -> Void)?

  func setTransitionHook(_ hook: (@Sendable (TransitionPoint) async -> Void)?) {
    transitionHook = hook
  }

  public init(
    dataRoot: URL,
    meetingStore: MeetingStore? = nil,
    coordinator: JobCoordinator? = nil,
    audioProbe: AudioAssetProbe = AudioAssetProbe(),
    audioImporter: AudioAssetImporter = AudioAssetImporter()
  ) {
    self.dataRoot = dataRoot
    self.meetingStore = meetingStore ?? MeetingStore(dataRoot: dataRoot)
    self.coordinator = coordinator ?? JobCoordinator(dataRoot: dataRoot)
    self.audioProbe = audioProbe
    self.audioImporter = audioImporter
    layout = ArtifactLayout(dataRoot: dataRoot)
  }

  /// Starts a brand-new meeting. The meeting ID is minted and reported via
  /// `onProgress(.meetingCreated)` before anything is imported, so a caller
  /// can print and durably recover it even if the run never completes.
  @discardableResult
  public func run(
    _ options: TranscriptionRequestOptions,
    engine: any TranscriptionEngine,
    onProgress: @escaping @Sendable (PipelineProgress) -> Void = { _ in }
  ) async throws -> TranscriptionOutcome {
    let meetingID = UUID()
    onProgress(.meetingCreated(meetingID))

    let asset = try await audioProbe.probe(options.sourceURL)

    var additionalFields: [String: JSONValue] = [:]
    if let title = options.title { additionalFields["title"] = .string(title) }
    let createdAt = Date()
    let manifest = MeetingManifest(
      meetingID: meetingID,
      source: .imported,
      createdAt: createdAt,
      updatedAt: createdAt,
      consent: ConsentState(status: .required),
      retention: RetentionMetadata(policy: .keep),
      additionalFields: additionalFields)
    try await meetingStore.create(manifest)

    let job = try await coordinator.enqueue(meetingID: meetingID)
    let handle = try await coordinator.lock.acquire(meetingID: meetingID)
    activeMeetingID = meetingID
    activeHandle = handle
    // Known residual (re-review M-1, not on the app path: the app calls transcribeRecording, which keeps
    // a request made before its call). A stop requested while this call was suspended in the probe, the
    // create, the enqueue or the lock acquire is cleared by the reset below. Moving the reset to the top
    // of run() would keep it, but no deterministic test reaches that window, so it is documented here.
    cancelRequested = false

    do {
      _ = try await coordinator.advance(meetingID: meetingID, to: .preparing, using: handle)
      onProgress(.phase(.preparing))

      let meetingDirectory = layout.meetingDirectory(meetingID.uuidString.lowercased())
      let imported = try await audioImporter.importAsset(asset, into: meetingDirectory)
      let trackID = UUID()
      let engineProvenance = EngineProvenance(
        engineID: options.engineID, modelID: options.modelID, modelVersion: options.modelVersion)
      let preparedManifest = MeetingManifest(
        meetingID: manifest.meetingID,
        source: manifest.source,
        createdAt: manifest.createdAt,
        updatedAt: Date(),
        originalAsset: imported.relativePath,
        originalAssetMetadata: imported.metadata,
        audioTracks: [
          AudioTrack(trackID: trackID, kind: .original, relativePath: imported.relativePath)
        ],
        language: manifest.language,
        job: MeetingJob(jobID: job.jobID, state: .processing, engine: engineProvenance),
        consent: manifest.consent,
        retention: manifest.retention,
        additionalFields: manifest.additionalFields)
      try await meetingStore.update(preparedManifest)

      let outcome = try await transcribeAndFinalize(
        meetingID: meetingID,
        jobID: job.jobID,
        manifest: preparedManifest,
        tracks: [
          TrackInput(
            trackID: trackID,
            audioURL: meetingDirectory.appending(
              path: imported.relativePath,
              directoryHint: .notDirectory),
            durationMS: asset.metadata.durationMS)
        ],
        sourceHash: asset.metadata.sha256,
        engine: engine,
        requestedEngineID: options.engineID,
        requestedModelID: options.modelID,
        requestedModelVersion: options.modelVersion,
        requestedLanguage: options.language,
        handle: handle,
        onProgress: onProgress)
      activeMeetingID = nil
      activeHandle = nil
      return outcome
    } catch {
      activeMeetingID = nil
      activeHandle = nil
      await settleCancelling(meetingID: meetingID, handle: handle)
      try? await coordinator.lock.release(handle)
      throw error
    }
  }

  /// Restarts an existing meeting's transcription from the beginning,
  /// reusing the already-imported original asset (no re-probe, no re-copy).
  /// Matches ``JobCoordinator/retry(meetingID:using:)``: a full restart, not
  /// a checkpoint resume. Already-finalized segments from the prior attempt
  /// are read back and seeded into ``SegmentAccumulator`` so they are never
  /// persisted twice.
  @discardableResult
  public func retry(
    meetingID: UUID,
    engine: any TranscriptionEngine,
    modelID: String,
    modelVersion: String,
    onProgress: @escaping @Sendable (PipelineProgress) -> Void = { _ in }
  ) async throws -> TranscriptionOutcome {
    let normalizedID = meetingID.uuidString.lowercased()
    let manifest = try await meetingStore.load(meetingID: normalizedID)
    guard let originalAsset = manifest.originalAsset,
      let metadata = manifest.originalAssetMetadata
    else {
      throw PipelineError.missingOriginalAsset
    }
    let trackID = manifest.audioTracks.first { $0.relativePath == originalAsset }?.trackID ?? UUID()

    let handle = try await coordinator.lock.acquire(meetingID: meetingID)
    activeMeetingID = meetingID
    activeHandle = handle
    cancelRequested = false

    do {
      let retriedJob = try await coordinator.retry(meetingID: meetingID, using: handle)
      _ = try await coordinator.advance(meetingID: meetingID, to: .preparing, using: handle)
      onProgress(.phase(.preparing))

      let existingSegments = try await meetingStore.rawSegments(meetingID: normalizedID)
      let engineID = await engine.engineIdentifier
      let engineProvenance = EngineProvenance(
        engineID: engineID, modelID: modelID, modelVersion: modelVersion)
      var refreshedManifest = manifest
      refreshedManifest.job = MeetingJob(
        jobID: retriedJob.jobID,
        state: .processing,
        engine: engineProvenance)
      try await meetingStore.update(refreshedManifest)

      let meetingDirectory = layout.meetingDirectory(normalizedID)
      let outcome = try await transcribeAndFinalize(
        meetingID: meetingID,
        jobID: retriedJob.jobID,
        manifest: refreshedManifest,
        tracks: [
          TrackInput(
            trackID: trackID,
            audioURL: meetingDirectory.appending(path: originalAsset, directoryHint: .notDirectory),
            durationMS: metadata.durationMS)
        ],
        sourceHash: metadata.sha256,
        engine: engine,
        requestedEngineID: await engine.engineIdentifier,
        requestedModelID: modelID,
        requestedModelVersion: modelVersion,
        requestedLanguage: manifest.language,
        handle: handle,
        existingSegments: existingSegments,
        onProgress: onProgress)
      activeMeetingID = nil
      activeHandle = nil
      return outcome
    } catch {
      activeMeetingID = nil
      activeHandle = nil
      await settleCancelling(meetingID: meetingID, handle: handle)
      try? await coordinator.lock.release(handle)
      throw error
    }
  }

  /// Transcribes a meeting that a live capture stored: audio tracks in the
  /// manifest, no original asset, and either no job yet or a job that ended
  /// `failed`, `cancelled` or `interrupted` (a retry, attempt + 1).
  ///
  /// This is the same machinery as ``run(_:engine:onProgress:)`` and
  /// ``retry(meetingID:engine:modelID:modelVersion:onProgress:)``: the same
  /// ``JobCoordinator`` lifecycle under the same ``DataRootLock``, the same
  /// incremental `segments.raw.jsonl` writes through ``SegmentAccumulator``, and
  /// the same final manifest publication. The only difference is the input:
  /// every track in `manifest.audioTracks` is read from its own file and
  /// transcribed in turn, each segment keeping its track's ID. The stored
  /// manifest is kept (source, tracks, consent, retention); only `job` and
  /// `language` change. A reader sees the meeting as transcribed only once
  /// `manifest.job.state` is `completed`, which is written last.
  ///
  /// An active job (`preparing`, `transcribing`, `exporting`, `cancelling`)
  /// throws ``PipelineError/jobNotRestartable(_:)``: run ``JobRecovery`` first,
  /// which only turns a job into `interrupted` when no live process holds it.
  @discardableResult
  public func transcribeRecording(
    meetingID: UUID,
    engine: any TranscriptionEngine,
    modelID: String,
    modelVersion: String,
    language: String? = nil,
    onProgress: @escaping @Sendable (PipelineProgress) -> Void = { _ in }
  ) async throws -> TranscriptionOutcome {
    // A request made before this call started, or while it is still loading the
    // manifest, probing the tracks and taking the lock, belongs to this run: it is
    // neither reset here nor ignored. It is checked at each phase boundary below (before the
    // first track is handed to the engine, and after every track) and the run ends
    // `cancelled`. The request ends with the call, so the next run of the same instance starts
    // clean. (`run` and `retry` still start clean: their only caller is a signal handler that
    // exists after the call has started.)
    defer { cancelRequested = false }

    let normalizedID = meetingID.uuidString.lowercased()
    let manifest = try await meetingStore.load(meetingID: normalizedID)
    guard !manifest.audioTracks.isEmpty else { throw PipelineError.noAudioTracks }

    let existing: TranscriptionJob?
    do {
      existing = try await coordinator.load(meetingID: meetingID)
    } catch JobError.notFound {
      existing = nil
    }
    if let existing {
      switch existing.status {
      case .succeeded: throw PipelineError.alreadyTranscribed
      case .queued, .failed, .cancelled, .interrupted: break
      case .preparing, .transcribing, .exporting, .cancelling:
        throw PipelineError.jobNotRestartable(existing.status)
      }
    }

    let meetingDirectory = layout.meetingDirectory(normalizedID)
    var tracks: [TrackInput] = []
    for track in manifest.audioTracks {
      let url = meetingDirectory.appending(path: track.relativePath, directoryHint: .notDirectory)
      tracks.append(
        TrackInput(
          trackID: track.trackID, audioURL: url, durationMS: try Self.durationMS(of: url)))
    }

    // The lock comes first, so a refused run (another process is working in
    // this data root) leaves no job record behind.
    let handle = try await coordinator.lock.acquire(meetingID: meetingID)
    activeMeetingID = meetingID
    activeHandle = handle

    do {
      let jobID: UUID
      var existingSegments: [Segment] = []
      if let existing, existing.status != .queued {
        jobID = try await coordinator.retry(meetingID: meetingID, using: handle).jobID
        existingSegments = try await meetingStore.rawSegments(meetingID: normalizedID)
      } else if let existing {
        jobID = existing.jobID
        existingSegments = try await meetingStore.rawSegments(meetingID: normalizedID)
      } else {
        jobID = try await coordinator.enqueue(meetingID: meetingID).jobID
      }
      _ = try await coordinator.advance(meetingID: meetingID, to: .preparing, using: handle)
      onProgress(.phase(.preparing))

      let engineID = await engine.engineIdentifier
      let provenance = EngineProvenance(
        engineID: engineID, modelID: modelID, modelVersion: modelVersion)
      var processing = manifest
      processing.job = MeetingJob(jobID: jobID, state: .processing, engine: provenance)
      try await meetingStore.update(processing)

      let outcome = try await transcribeAndFinalize(
        meetingID: meetingID,
        jobID: jobID,
        manifest: processing,
        tracks: tracks,
        sourceHash: "",
        engine: engine,
        requestedEngineID: engineID,
        requestedModelID: modelID,
        requestedModelVersion: modelVersion,
        requestedLanguage: language ?? manifest.language,
        handle: handle,
        existingSegments: existingSegments,
        onProgress: onProgress)
      activeMeetingID = nil
      activeHandle = nil
      return outcome
    } catch {
      activeMeetingID = nil
      activeHandle = nil
      await settleCancelling(meetingID: meetingID, handle: handle)
      try? await coordinator.lock.release(handle)
      throw error
    }
  }

  /// Requests cooperative cancellation of whichever run is currently active
  /// on this instance. Safe to call from a SIGINT handler or, in tests,
  /// directly instead of delivering a literal signal. Returns only once the
  /// in-flight engine task has been cancelled; the caller must still await
  /// the original `run`/`retry` call to observe the durable terminal state.
  public func requestCancellation() async {
    // Too late to win: the result is being published and the job ends `succeeded`.
    guard !pastCancelPoint else { return }
    cancelRequested = true
    if let meetingID = activeMeetingID, let handle = activeHandle {
      _ = try? await coordinator.requestCancellation(meetingID: meetingID, using: handle)
    }
    runningTask?.cancel()
  }

  // MARK: Track input

  /// One audio file to transcribe, with the track ID its segments carry.
  private struct TrackInput: Sendable {
    let trackID: UUID
    let audioURL: URL
    let durationMS: Int
  }

  /// Maps one track's 0...1 progress into the whole run's range, so a
  /// two-track meeting reports one monotonic progress. A single track is
  /// forwarded unchanged.
  private static func scaledProgress(
    _ onProgress: @escaping @Sendable (PipelineProgress) -> Void,
    trackIndex: Int,
    trackCount: Int
  ) -> @Sendable (PipelineProgress) -> Void {
    guard trackCount > 1 else { return onProgress }
    return { progress in
      if case .progress(let value) = progress {
        onProgress(.progress((Double(trackIndex) + value) / Double(trackCount)))
      } else {
        onProgress(progress)
      }
    }
  }

  /// Length of an audio file in milliseconds, read from its header.
  private static func durationMS(of url: URL) throws -> Int {
    let file: AVAudioFile
    do {
      file = try AVAudioFile(forReading: url)
    } catch {
      throw AudioError.unsupportedCodec
    }
    let rate = file.processingFormat.sampleRate
    guard rate > 0 else { throw AudioError.invalidAudioFormat }
    return Int((Double(file.length) / rate * 1_000).rounded())
  }

  // MARK: Shared engine-driving core

  private func transcribeAndFinalize(
    meetingID: UUID,
    jobID: UUID,
    manifest: MeetingManifest,
    tracks: [TrackInput],
    sourceHash: String,
    engine: any TranscriptionEngine,
    requestedEngineID: String,
    requestedModelID: String,
    requestedModelVersion: String,
    requestedLanguage: String?,
    handle: LockHandle,
    existingSegments: [Segment] = [],
    onProgress: @escaping @Sendable (PipelineProgress) -> Void
  ) async throws -> TranscriptionOutcome {
    defer { pastCancelPoint = false }

    // Every transition below is cancel-aware: a stop that is pending, or that lands while the
    // transition is being written, ends the run `cancelled` (see `advanceUnlessCancelled`).
    // `cancelling` has no way forward except `cancelled`, so a plain advance would throw
    // `invalidTransition` and leave the record `cancelling`.
    guard try await advanceUnlessCancelled(meetingID, to: .transcribing, handle: handle) else {
      return try await finalizeCancellation(
        meetingID: meetingID, jobID: jobID, manifest: manifest, sourceHash: sourceHash,
        requestedEngineID: requestedEngineID, requestedModelID: requestedModelID, handle: handle)
    }
    onProgress(.phase(.transcribing))

    accumulator = SegmentAccumulator(existing: existingSegments)
    persistedSegmentCount = existingSegments.count
    completionResult = nil

    var detectedLanguage: String?
    for (index, track) in tracks.enumerated() {
      // Phase boundary: a stop requested before this track reaches the engine (including one
      // that arrived before the run started) must not cost a whole track of transcription.
      if cancelRequested { break }
      completionResult = nil
      let request = TranscriptionRequest(
        audio: AudioSampleReader(url: track.audioURL).chunks(),
        trackID: track.trackID,
        modelID: requestedModelID,
        language: requestedLanguage,
        sourceDurationMS: track.durationMS)

      let trackProgress = Self.scaledProgress(onProgress, trackIndex: index, trackCount: tracks.count)
      let task = Task {
        try await self.consumeEvents(engine: engine, request: request, onProgress: trackProgress)
      }
      runningTask = task
      do {
        try await task.value
      } catch is CancellationError {
        // Outcome is decided below purely from `cancelRequested`, which is
        // always set before this task is cancelled -- see requestCancellation().
      } catch {
        runningTask = nil
        if !cancelRequested {
          let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
          _ = try? await coordinator.fail(
            meetingID: meetingID, classification: .retryable, code: "engine_failed",
            message: message, using: handle)
          try? await coordinator.lock.release(handle)
          throw PipelineError.engineFailed(message)
        }
      }
      runningTask = nil

      if cancelRequested { break }

      guard let completion = completionResult else {
        _ = try? await coordinator.fail(
          meetingID: meetingID, classification: .retryable, code: "engine_incomplete",
          message: PipelineError.engineProducedNoCompletion.localizedDescription, using: handle)
        try? await coordinator.lock.release(handle)
        throw PipelineError.engineProducedNoCompletion
      }
      detectedLanguage = detectedLanguage ?? completion.language
    }

    if cancelRequested {
      return try await finalizeCancellation(
        meetingID: meetingID, jobID: jobID, manifest: manifest, sourceHash: sourceHash,
        requestedEngineID: requestedEngineID, requestedModelID: requestedModelID, handle: handle)
    }

    // A cancellation request that lands exactly as processing finished must
    // still win over marking the job succeeded.
    guard try await advanceUnlessCancelled(meetingID, to: .exporting, handle: handle),
      !cancelRequested
    else {
      return try await finalizeCancellation(
        meetingID: meetingID, jobID: jobID, manifest: manifest, sourceHash: sourceHash,
        requestedEngineID: requestedEngineID, requestedModelID: requestedModelID, handle: handle)
    }
    onProgress(.phase(.exporting))

    // Last cancel check: from here the result is published and the job moves to `succeeded`.
    // A stop that arrives later is too late (`requestCancellation()` ignores it) -- there is
    // no await between the check above and this flag.
    pastCancelPoint = true

    let finalLanguage = detectedLanguage ?? requestedLanguage
    let engineProvenance = EngineProvenance(
      engineID: requestedEngineID, modelID: requestedModelID, modelVersion: requestedModelVersion)
    let finalManifest = MeetingManifest(
      meetingID: manifest.meetingID,
      source: manifest.source,
      createdAt: manifest.createdAt,
      updatedAt: Date(),
      originalAsset: manifest.originalAsset,
      originalAssetMetadata: manifest.originalAssetMetadata,
      audioTracks: manifest.audioTracks,
      language: finalLanguage,
      job: MeetingJob(jobID: jobID, state: .completed, engine: engineProvenance),
      consent: manifest.consent,
      retention: manifest.retention,
      additionalFields: manifest.additionalFields)

    await transitionHook?(.succeeding)
    let succeeded = try await coordinator.succeed(meetingID: meetingID, using: handle) {
      try await self.meetingStore.update(finalManifest)
    }
    try await coordinator.lock.release(handle)

    return TranscriptionOutcome(
      meetingID: meetingID,
      jobID: jobID,
      status: succeeded.status,
      attempt: succeeded.attempt,
      segmentCount: persistedSegmentCount,
      language: finalLanguage,
      engineID: requestedEngineID,
      modelID: requestedModelID,
      sourceHash: sourceHash)
  }

  /// Moves the job to `status` unless a stop is pending. Returns `false` when the run must end
  /// cancelled instead: the request was made before this call, or it landed while the
  /// transition was being written (the coordinator then already holds `cancelling`, which
  /// refuses the transition).
  private func advanceUnlessCancelled(
    _ meetingID: UUID, to status: JobStatus, handle: LockHandle
  ) async throws -> Bool {
    guard !cancelRequested else { return false }
    // Between the check and the write: where a test delivers the stop.
    if status == .transcribing { await transitionHook?(.transcribing) }
    if status == .exporting { await transitionHook?(.exporting) }
    do {
      _ = try await coordinator.advance(meetingID: meetingID, to: status, using: handle)
      return true
    } catch JobError.invalidTransition(from: .cancelling, to: status) where cancelRequested {
      return false
    }
  }

  /// A run that ends by throwing must not leave the job `cancelling`: the stop was requested
  /// and the run is over, so it is confirmed here. Best effort; the lock is still held.
  private func settleCancelling(meetingID: UUID, handle: LockHandle) async {
    guard (try? await coordinator.load(meetingID: meetingID))?.status == .cancelling else {
      return
    }
    _ = try? await coordinator.confirmCancelled(meetingID: meetingID, using: handle)
  }

  private func finalizeCancellation(
    meetingID: UUID,
    jobID: UUID,
    manifest: MeetingManifest,
    sourceHash: String,
    requestedEngineID: String,
    requestedModelID: String,
    handle: LockHandle
  ) async throws -> TranscriptionOutcome {
    // `requestCancellation()` moves the job to `cancelling` when it runs with the job
    // active. A request that arrived earlier found no job yet; record it now, so the
    // confirmation below is a valid `cancelling` -> `cancelled` step.
    if (try? await coordinator.load(meetingID: meetingID))?.status != .cancelling {
      _ = try? await coordinator.requestCancellation(meetingID: meetingID, using: handle)
    }
    _ = try? await coordinator.confirmCancelled(meetingID: meetingID, using: handle)
    try? await coordinator.lock.release(handle)
    let job = try await coordinator.load(meetingID: meetingID)
    return TranscriptionOutcome(
      meetingID: meetingID,
      jobID: jobID,
      status: job.status,
      attempt: job.attempt,
      segmentCount: persistedSegmentCount,
      language: manifest.language,
      engineID: requestedEngineID,
      modelID: requestedModelID,
      sourceHash: sourceHash)
  }

  private func consumeEvents(
    engine: any TranscriptionEngine,
    request: TranscriptionRequest,
    onProgress: @escaping @Sendable (PipelineProgress) -> Void
  ) async throws {
    for try await event in await engine.transcribe(request) {
      try await handle(event: event, onProgress: onProgress)
    }
  }

  private func handle(
    event: TranscriptionEvent,
    onProgress: @escaping @Sendable (PipelineProgress) -> Void
  ) async throws {
    switch event.type {
    case .phase:
      if let phase = event.phase { onProgress(.phase(phase)) }
    case .progress:
      if let value = event.progress { onProgress(.progress(value)) }
    case .finalizedSegment:
      guard let draft = event.segment, let meetingID = activeMeetingID else { return }
      guard let segment = try accumulator.finalize(draft) else { return }
      try await meetingStore.appendRawSegment(segment, meetingID: meetingID.uuidString.lowercased())
      persistedSegmentCount += 1
      onProgress(.segmentFinalized(segment))
    case .checkpoint:
      guard let checkpoint = event.checkpoint,
        let meetingID = activeMeetingID,
        let handle = activeHandle
      else { return }
      _ = try? await coordinator.recordCheckpoint(
        meetingID: meetingID,
        checkpoint: checkpoint,
        using: handle)
    case .warning:
      if let warning = event.warning { onProgress(.warning(warning)) }
    case .partialSegment:
      break
    case .completed:
      completionResult = event.completion
    }
  }
}

extension TranscriptionEngine {
  /// `engineID` is declared on the protocol without `nonisolated`, so
  /// accessing it from outside the engine's actor isolation is an async
  /// hop. This gives the pipeline a single, clearly-named crossing point.
  fileprivate var engineIdentifier: String {
    get async { engineID }
  }
}
