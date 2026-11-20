import Combine
import Foundation
import SymDictationCore

// Push-to-talk dictation, hosted by the Desktop app. Ported from the former
// Meet agent's Dictation folder (the agent was removed in D4; see git history).
//
// Dictation is the one place in the app that listens to the keyboard, writes
// the pasteboard and posts key events. Nothing outside this folder starts it:
// only the person using the app switches it on, from Settings
// (`DictationSettingsSection`). `DictationIsolationTests` guards that.

/// Preference keys of dictation. The names are the ones the Meet agent used;
/// they now live in the Desktop defaults domain (`DictationMigration` copies
/// them over once).
enum DictationPreferenceKey {
    static let enabled = "dictation.enabled"
    static let hotkey = "dictation.hotkey"
    static let alwaysType = "dictation.alwaysType"
    static let vaultPath = "dictation.vaultPath"
    static let engine = "dictation.engine"
    /// `Date` set once the one-time copy from the Meet agent's domain ran.
    static let migrationMarker = "dictation.migration.v1"
    /// `Bool` set by the migration when dictation was on in the Meet agent: shows a one-time
    /// hint in Settings. It is only a hint; it never turns anything on.
    static let migrationWasEnabled = "dictation.migration.wasEnabled"
}

/// Which speech engine dictation uses.
enum DictationEngineChoice: String, CaseIterable, Identifiable {
    case parakeet
    case whisperKit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .parakeet: "Parakeet Ultra (recommended)"
        case .whisperKit: "WhisperKit (fallback)"
        }
    }

    /// Segment label of the two-option picker (FORM-5).
    var shortTitle: String {
        switch self {
        case .parakeet: "Parakeet"
        case .whisperKit: "WhisperKit"
        }
    }
}

extension DictationHotkey {
    var title: String {
        switch self {
        case .fn: "Fn / Globe key"
        case .rightOption: "Right Option key"
        }
    }

    /// Segment label of the two-option picker (FORM-5).
    var shortTitle: String {
        switch self {
        case .fn: "Fn / Globe"
        case .rightOption: "Right Option"
        }
    }
}

/// Persisted dictation preferences. Off by default; nothing here records history or audio.
@MainActor
final class DictationSettings: ObservableObject {
    private typealias Key = DictationPreferenceKey

    private let defaults: UserDefaults
    private let activeVaultPath: () -> String?

    @Published var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Key.enabled)
            // Turning it on answers the one-time hint.
            if isEnabled { dismissMigrationHint() }
        }
    }
    @Published var hotkey: DictationHotkey {
        didSet { defaults.set(hotkey.rawValue, forKey: Key.hotkey) }
    }
    /// Type text instead of pasting in every app (Chromium and Electron targets always type).
    @Published var alwaysType: Bool {
        didSet { defaults.set(alwaysType, forKey: Key.alwaysType) }
    }
    /// Optional override of the vault that holds `.symdesk/dictation/*.md`. Empty means the
    /// vault that is active in Desktop.
    @Published var vaultPath: String {
        didSet { defaults.set(vaultPath, forKey: Key.vaultPath) }
    }
    /// The Meet agent had dictation on. Settings offers to turn it on here, once. Only a hint:
    /// it never turns anything on.
    @Published private(set) var migrationHintPending: Bool

    /// Ends the hint for good (dismissed, or dictation was turned on).
    func dismissMigrationHint() {
        defaults.removeObject(forKey: Key.migrationWasEnabled)
        if migrationHintPending { migrationHintPending = false }
    }

    @Published var engine: DictationEngineChoice {
        didSet { defaults.set(engine.rawValue, forKey: Key.engine) }
    }

    /// `activeVaultPath` answers "which vault is open in Desktop"; the app passes
    /// `VaultConfig.vaultPath`, tests pass a fake.
    init(defaults: UserDefaults = .standard, activeVaultPath: @escaping () -> String? = { nil }) {
        self.defaults = defaults
        self.activeVaultPath = activeVaultPath
        isEnabled = defaults.bool(forKey: Key.enabled)
        migrationHintPending = defaults.bool(forKey: Key.migrationWasEnabled)
        hotkey = defaults.string(forKey: Key.hotkey).flatMap(DictationHotkey.init) ?? .fn
        alwaysType = defaults.bool(forKey: Key.alwaysType)
        vaultPath = defaults.string(forKey: Key.vaultPath) ?? ""
        engine = defaults.string(forKey: Key.engine).flatMap(DictationEngineChoice.init) ?? .parakeet
    }

    /// The vault dictation reads its vocabulary from: the override wins, then the vault that is
    /// active in Desktop, then `SYMDESK_VAULT`.
    func vaultLoader(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> DictationVaultLoader
    {
        if let path = Self.nonEmpty(vaultPath) {
            return DictationVaultLoader(vaultURL: Self.url(forPath: path))
        }
        if let path = activeVaultPath().flatMap(Self.nonEmpty) {
            return DictationVaultLoader(vaultURL: Self.url(forPath: path))
        }
        return DictationVaultLoader(environment: environment)
    }

    /// The vault the loader would read, for display. `nil` when there is none.
    func effectiveVaultPath(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> String?
    {
        vaultLoader(environment: environment).vaultURL?.path
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func url(forPath path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}
