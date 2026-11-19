import SymDictationCore
import XCTest

@testable import SymDesk

/// Ported from the Meet agent's `DictationSettingsTests`, plus the Desktop vault default.
@MainActor
final class DictationSettingsTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let name = "dictation-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    func testDictationIsOffByDefaultWithFnAndParakeet() {
        let settings = DictationSettings(defaults: makeDefaults())
        XCTAssertFalse(settings.isEnabled)
        XCTAssertEqual(settings.hotkey, .fn)
        XCTAssertEqual(settings.engine, .parakeet)
        XCTAssertFalse(settings.alwaysType)
        XCTAssertTrue(settings.vaultPath.isEmpty)
    }

    func testChangesPersistAcrossInstances() {
        let defaults = makeDefaults()
        let first = DictationSettings(defaults: defaults)
        first.hotkey = .rightOption
        first.isEnabled = true
        first.alwaysType = true
        first.engine = .whisperKit
        first.vaultPath = "~/Vault"

        let second = DictationSettings(defaults: defaults)
        XCTAssertEqual(second.hotkey, .rightOption)
        XCTAssertTrue(second.isEnabled)
        XCTAssertTrue(second.alwaysType)
        XCTAssertEqual(second.engine, .whisperKit)
        XCTAssertEqual(second.vaultPath, "~/Vault")
    }

    func testTheKeysKeepTheNamesTheAgentUsed() {
        let defaults = makeDefaults()
        let settings = DictationSettings(defaults: defaults)
        settings.isEnabled = true
        settings.hotkey = .rightOption
        settings.alwaysType = true
        settings.vaultPath = "/v"
        settings.engine = .whisperKit
        XCTAssertEqual(defaults.bool(forKey: "dictation.enabled"), true)
        XCTAssertEqual(defaults.string(forKey: "dictation.hotkey"), "rightOption")
        XCTAssertEqual(defaults.bool(forKey: "dictation.alwaysType"), true)
        XCTAssertEqual(defaults.string(forKey: "dictation.vaultPath"), "/v")
        XCTAssertEqual(defaults.string(forKey: "dictation.engine"), "whisperKit")
    }

    /// The override wins, then the vault active in Desktop, then SYMDESK_VAULT.
    func testVaultResolutionOrder() {
        var active: String? = nil
        let settings = DictationSettings(defaults: makeDefaults(), activeVaultPath: { active })
        XCTAssertNil(settings.vaultLoader(environment: [:]).vaultURL)
        XCTAssertEqual(
            settings.vaultLoader(environment: ["SYMDESK_VAULT": "/env/vault"]).vaultURL?.path,
            "/env/vault")

        active = "/desktop/vault"
        XCTAssertEqual(
            settings.vaultLoader(environment: ["SYMDESK_VAULT": "/env/vault"]).vaultURL?.path,
            "/desktop/vault")
        XCTAssertEqual(settings.effectiveVaultPath(environment: [:]), "/desktop/vault")

        settings.vaultPath = "/setting/vault"
        XCTAssertEqual(
            settings.vaultLoader(environment: ["SYMDESK_VAULT": "/env/vault"]).vaultURL?.path,
            "/setting/vault")

        // Blank spaces are no override.
        settings.vaultPath = "   "
        XCTAssertEqual(settings.effectiveVaultPath(environment: [:]), "/desktop/vault")
    }

    func testHintsContainNoDashesUsedAsPunctuation() {
        let reasons: [CardReason] = [
            .secureInput, .accessibilityMissing, .noTextField, .documentChanged, .insertFailed,
        ]
        let notices: [DictationNotice] = [
            .microphoneUnavailable("x"), .transcriptionFailed("x"), .nothingHeard,
        ]
        let texts =
            reasons.map(DictationHints.cardTitle(for:)) + notices.map(DictationHints.message(for:))
            + [
                DictationStatusText.hint(hotkey: .fn), LegacyAgent.message(for: .installed),
                DictationStatusText.failureDetail("The model download failed."),
                DictationStatusText.migrationHint,
            ]
        for text in texts {
            XCTAssertFalse(text.contains("\u{2014}"), "em dash in: \(text)")
            XCTAssertFalse(text.contains("\u{2013}"), "en dash in: \(text)")
            XCTAssertFalse(text.isEmpty)
        }
    }

    func testStatusTextCoversEveryStatus() {
        let statuses: [DictationService.Status] = [
            .off, .needsMicrophone, .preparingModel(progress: 0.5), .needsAccessibility, .ready,
            .failed("boom"),
        ]
        for status in statuses {
            XCTAssertFalse(DictationStatusText.label(for: status).isEmpty)
            _ = DictationStatusText.tone(for: status)
        }
        // The label stays short; cause and next step live in the notice.
        XCTAssertEqual(DictationStatusText.label(for: .failed("boom")), "Speech model failed")
        XCTAssertEqual(DictationStatusText.tone(for: .failed("boom")), .critical)
    }

    func testAFailureNamesTheCauseAndTheNextStep() {
        let detail = DictationStatusText.failureDetail("The model download failed.")
        XCTAssertTrue(detail.contains("The model download failed."))
        XCTAssertTrue(detail.contains("Try Again"), detail)
        // A cause without a final stop still reads as sentences.
        XCTAssertTrue(DictationStatusText.failureDetail("offline").contains("offline."))
    }

    func testTheMigrationHintSaysWhereToTurnItOn() {
        XCTAssertEqual(
            DictationStatusText.migrationHint,
            "Dictation was on in the old Meet agent. Turn it on here to use it in Symaira Desktop.")
    }

    func testTheTwoOptionPickersHaveShortSegmentTitles() {
        for hotkey in DictationHotkey.allCases {
            XCTAssertLessThanOrEqual(hotkey.shortTitle.count, 14, hotkey.shortTitle)
        }
        for engine in DictationEngineChoice.allCases {
            XCTAssertLessThanOrEqual(engine.shortTitle.count, 14, engine.shortTitle)
        }
        XCTAssertEqual(DictationHotkey.allCases.count, 2)
        XCTAssertEqual(DictationEngineChoice.allCases.count, 2)
        XCTAssertEqual(DictationEngineChoice.parakeet.shortTitle, "Parakeet")
        XCTAssertEqual(DictationEngineChoice.whisperKit.shortTitle, "WhisperKit")
    }
}
