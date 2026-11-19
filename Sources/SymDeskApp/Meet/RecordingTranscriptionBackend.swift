import Foundation
import SymMeetCore
import SymMeetWhisperKit

// The model side of in-process transcription: is the speech model on this Mac, put it there
// (the only network access, and only for a job the user started), and build the engine.
// `MeetingProcessor` reaches all of it through `RecordingTranscriptionBackend`, so tests
// substitute a fake and never download or load a model.

/// A ready engine and the provenance the finished job records in the manifest.
struct PreparedTranscriptionEngine: Sendable {
    let engine: any TranscriptionEngine
    let modelID: String
    let modelVersion: String
}

protocol RecordingTranscriptionBackend: Sendable {
    /// Size of the download, for the caption before the user presses Transcribe.
    var modelDownloadBytes: Int64? { get }
    /// Reads the local cache only; never touches the network.
    func isModelInstalled() async -> Bool
    /// Downloads and publishes the model. The one place that uses the network.
    func installModel(progress: @escaping @Sendable (Double) -> Void) async throws
    func makeEngine() async throws -> PreparedTranscriptionEngine
}

/// The production backend: the WhisperKit model `symmeet transcribe` uses, from the same
/// `ModelStore` (`$XDG_CACHE_HOME/symmeet/models`, default `~/.cache/symmeet/models`).
struct LocalWhisperKitBackend: RecordingTranscriptionBackend {
    /// `symmeet transcribe` uses `tiny` unless `--model` is given
    /// (`meet/Sources/symmeet/Commands/TranscribeCommand.swift`). The language is detected,
    /// as with `--language auto`. There is no settings file for either.
    static let defaultModelID = "tiny"

    private let modelID: String
    private let store: ModelStore
    let modelDownloadBytes: Int64?

    /// `store` uses the beta catalog (`ModelStore`'s default), which also gives the size shown
    /// before the download.
    init(modelID: String = LocalWhisperKitBackend.defaultModelID, store: ModelStore = ModelStore()) {
        self.modelID = modelID
        self.store = store
        modelDownloadBytes = ModelCatalog.beta.descriptor(for: modelID)?.expectedSizeBytes
    }

    func isModelInstalled() async -> Bool {
        (try? await store.verify(id: modelID)) != nil
    }

    func installModel(progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await WhisperKitModelInstaller(store: store).install(id: modelID, progress: progress)
    }

    func makeEngine() async throws -> PreparedTranscriptionEngine {
        let record = try await store.verify(id: modelID)
        let engine = try await WhisperKitEngine(modelID: modelID, modelStore: store)
        return PreparedTranscriptionEngine(
            engine: engine, modelID: record.descriptor.id,
            modelVersion: record.descriptor.upstreamRevision)
    }
}
