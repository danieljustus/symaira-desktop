import Foundation
import SymMeetCore
import SymMeetWhisperKit

// The model side of in-process transcription: is the speech model on this Mac (a cheap presence
// check for the screen, one SHA-256 check per job), put it there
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
    /// The model is in the local cache: a directory and its metadata, no hashing and no network.
    /// For the Meetings screen, the refresh after every job and the automatic-start decision,
    /// which all run often.
    func isModelPresent() async -> Bool
    /// The cached model is complete (its SHA-256 matches). Hashes the whole payload, so it runs
    /// once per job start (`MeetingProcessor.run`) and nowhere else. Never touches the network.
    func isModelVerified() async -> Bool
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

    func isModelPresent() async -> Bool {
        // `list()` reads the metadata and checks the payload folder exists; it does not hash.
        let records = try? await store.list()
        return records?.first { $0.descriptor.id == modelID }?.status == .installed
    }

    func isModelVerified() async -> Bool {
        (try? await store.verify(id: modelID)) != nil
    }

    func installModel(progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await WhisperKitModelInstaller(store: store).install(id: modelID, progress: progress)
    }

    /// Called after `isModelVerified()` of the same job: the engine loads the model without
    /// hashing it again.
    func makeEngine() async throws -> PreparedTranscriptionEngine {
        guard let descriptor = await store.catalog.descriptor(for: modelID) else {
            throw WhisperKitEngineError.modelUnavailable
        }
        let engine = try await WhisperKitEngine(verifiedModelID: modelID, modelStore: store)
        return PreparedTranscriptionEngine(
            engine: engine, modelID: descriptor.id, modelVersion: descriptor.upstreamRevision)
    }
}
