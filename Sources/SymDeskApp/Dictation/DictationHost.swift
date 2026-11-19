import Foundation
import SymDeskCore

/// App-scope owner of dictation, created once with the app, outside any view or `.task`, like
/// `RecordingHost` for the recorder. Dictation therefore keeps working after every window is
/// closed.
///
/// This file imports `SymDeskCore` (for the active vault) and must not import a Meet module:
/// `ModelCatalog` and `ModelDescriptor` exist in both.
@MainActor
final class DictationHost {
    static let shared = DictationHost()

    let settings: DictationSettings
    let service: DictationService

    /// Copies the agent's dictation settings over first, so the settings object reads them.
    init(
        defaults: UserDefaults = .standard,
        legacyReader: some LegacyPreferencesReading = CFLegacyPreferencesReader()
    ) {
        DictationMigration.migrateIfNeeded(into: defaults, reader: legacyReader)
        let settings = DictationSettings(
            defaults: defaults, activeVaultPath: { VaultConfig.vaultPath() })
        self.settings = settings
        service = DictationService(settings: settings)
    }

    /// Called once from the app at launch. Does nothing unless dictation is enabled and the
    /// permissions are already granted; never prompts.
    func resumeIfEnabled() {
        service.resumeIfEnabled()
    }

    /// The app is quitting: abandon a running dictation and restore the clipboard at once.
    func shutdown() {
        service.prepareForTermination()
    }
}
