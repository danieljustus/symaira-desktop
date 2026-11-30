import AppKit
import Foundation
import SwiftUI
import SymDeskCore

// Custom entry point so that CLI flags like --version are handled before
// the SwiftUI app lifecycle initializes NSApplication and opens a window.

let arguments = CommandLine.arguments.dropFirst()

if arguments.contains("--version") {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    print("symaira version \(version)")
    exit(0)
}

// The hosted test app must not run launch-time migrations: they write markers
// into the real `.standard` domain when XCTest injects the test bundle. The
// migrations themselves are covered by tests with injected stores. The flag
// exists only in the test action of the SymDesk scheme.
let hostedTests = ProcessInfo.processInfo.environment["SYMAIRA_TEST_MODE"] == "1"
if !hostedTests {
// One-time copy of the old Desktop defaults domain into `com.symaira`.
// This MUST run before the Brain and Meet hops: those previously wrote into
// the still-empty new domain, and the identity copy then treated their stale
// values as "already set" and kept them over the user's real Desktop values
// (review I1). It runs before the first scene so every `@AppStorage` reads the
// migrated value on its first frame.
let identityMigration = AppIdentityMigration.migrateIfNeeded()

// Copy the Meet agent's dictation preferences before SwiftUI creates the app.
// `SymDeskApp` reads `dictation.enabled` through `@AppStorage`; `DictationHost`
// calls this again and the marker makes that a no-op. The switch is never copied.
let dictationMigration = DictationMigration.migrateIfNeeded()

// Copy the old Symaira Brain app's few settings (binary path, Dry Run when it was on, appearance,
// Check on Launch) before the first scene is built, so every `@AppStorage` of the Agents area and
// the Updates section reads them from its first frame. It only reads the Brain domain, never
// overwrites a key set here and runs once (`brain.migration.v1`); the notice it leaves is shown by
// the main window (`BrainMigrationNoticeBanner`).
let brainMigration = BrainSettingsMigration.migrateIfNeeded()

// The one-time token copy surfaces a re-entry hint only when it actually
// failed; a dismissed keychain prompt stays retryable (I2).
let tokenMigration = ServerConnectionConfig.migrateTokenIfNeeded()

// The new bundle ID cannot inherit permissions, bookmarks, login items or
// Shortcuts. Show a guided, item-accurate hint once; never on a fresh install.
FirstLaunchNotice.markLaunched(summary: FirstLaunchNotice.MigrationSummary(
    defaultsCopied: identityMigration.copied,
    defaultsKept: identityMigration.keptExisting,
    brainCopied: brainMigration.copied,
    brainKept: brainMigration.keptExisting,
    dictationCopied: dictationMigration.copied,
    dictationKept: dictationMigration.keptExisting,
    tokenCopied: tokenMigration.copied,
    tokenKeptExisting: tokenMigration.keptExisting,
    tokenNeedsReentry: tokenMigration.needsReentry,
    tokenDenied: tokenMigration.denied,
    tokenUpgradeEvidence: tokenMigration.hadUpgradeEvidence,
    tokenReentryHint: ServerTokenMigration.reentryHint))
}

// XCTest injects its bundle into the host app. A headless delegate keeps the
// run loop alive without constructing the production scene, which would
// persist window frames, status-item visibility and @AppStorage values into
// the real `.standard` domain (issue #1422). Production still calls the real
// app entry point unchanged.
private final class HeadlessTestAppDelegate: NSObject, NSApplicationDelegate {}
private var headlessTestDelegate: NSObject?

if hostedTests {
    let delegate = HeadlessTestAppDelegate()
    headlessTestDelegate = delegate
    let application = NSApplication.shared
    application.delegate = delegate
    application.setActivationPolicy(.prohibited)
    application.run()
} else {
    SymDeskApp.main()
}
