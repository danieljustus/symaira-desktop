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
    /// Checks that the cached model is unchanged since install (its SHA-256 still matches the one
    /// recorded then) and returns the record that proves it, or `nil`. Hashes the whole payload,
    /// so it runs once per job start (`MeetingProcessor.run`) and nowhere else. Never touches the
    /// network.
    func verifyModel() async -> VerifiedModelRecord?
    /// Downloads and publishes the model, and returns the record of its own verification. The one
    /// place that uses the network.
    func installModel(progress: @escaping @Sendable (Double) -> Void) async throws -> VerifiedModelRecord
    /// Builds the engine from the record that `verifyModel` or `installModel` returned, so the
    /// payload is not hashed a second time and an unverified model cannot be loaded.
    func makeEngine(verified record: VerifiedModelRecord) async throws -> PreparedTranscriptionEngine
}

/// The production backend: the WhisperKit model the former `symmeet transcribe` used, from the same
/// `ModelStore` (`$XDG_CACHE_HOME/symmeet/models`, default `~/.cache/symmeet/models`).
struct LocalWhisperKitBackend: RecordingTranscriptionBackend {
    /// The former `symmeet transcribe` used `tiny` unless `--model` was given (the program was
    /// removed in D4; see git history). The language is detected, as with `--language auto`. There is no settings file for either.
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

    func verifyModel() async -> VerifiedModelRecord? {
        try? await store.verify(id: modelID)
    }

    func installModel(progress: @escaping @Sendable (Double) -> Void) async throws -> VerifiedModelRecord {
        // The installer keeps a folder that already exists and verifies it, so a damaged model
        // has to go first or the download would end in the same "damaged" error.
        try await discardDamagedModel()
        return try await WhisperKitModelInstaller(store: store).install(id: modelID, progress: progress)
    }

    /// Removes the cached model when it is there and its SHA-256 does not match. An intact,
    /// missing or incompatible model is left alone. Only called from the user's own download.
    func discardDamagedModel() async throws {
        do {
            _ = try await store.verify(id: modelID)
        } catch ModelError.corruptModel {
            try await store.remove(id: modelID)
        } catch {
        }
    }

    func makeEngine(verified record: VerifiedModelRecord) async throws -> PreparedTranscriptionEngine {
        let engine = try await WhisperKitEngine(verified: record, modelStore: store)
        return PreparedTranscriptionEngine(
            engine: engine, modelID: record.descriptor.id,
            modelVersion: record.descriptor.upstreamRevision)
    }
}
