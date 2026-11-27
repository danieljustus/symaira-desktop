import SwiftUI

// Custom entry point so that CLI flags like --version are handled before
// the SwiftUI app lifecycle initializes NSApplication and opens a window.

let arguments = CommandLine.arguments.dropFirst()

if arguments.contains("--version") {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    print("symaira version \(version)")
    exit(0)
}

// One-time copy of the old Desktop defaults domain into `com.symaira`.
// This MUST run before the Brain and Meet hops: those previously wrote into
// the still-empty new domain, and the identity copy then treated their stale
// values as "already set" and kept them over the user's real Desktop values
// (review I1). It runs before the first scene so every `@AppStorage` reads the
// migrated value on its first frame.
AppIdentityMigration.migrateIfNeeded()

// Copy the Meet agent's dictation preferences before SwiftUI creates the app. `SymDeskApp`
// reads `dictation.enabled` through `@AppStorage`; running the migration here, and only
// then `SymDeskApp.main()`, makes the order a fact of the code and not a matter of when
// SwiftUI happens to read a property. `DictationHost` calls it again; the marker makes
// that a no-op. The switch itself is never copied (DictationMigration).
DictationMigration.migrateIfNeeded()

// Copy the old Symaira Brain app's few settings (binary path, Dry Run when it was on, appearance,
// Check on Launch) before the first scene is built, so every `@AppStorage` of the Agents area and
// the Updates section reads them from its first frame. It only reads the Brain domain, never
// overwrites a key set here and runs once (`brain.migration.v1`); the notice it leaves is shown by
// the main window (`BrainMigrationNoticeBanner`).
BrainSettingsMigration.migrateIfNeeded()

// The new bundle ID cannot inherit permissions, bookmarks, login items or
// Shortcuts. Show the guided first-launch hint once (never a permission ask).
FirstLaunchNotice.markLaunched()

SymDeskApp.main()
