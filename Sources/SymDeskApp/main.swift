import SwiftUI

// Custom entry point so that CLI flags like --version are handled before
// the SwiftUI app lifecycle initializes NSApplication and opens a window.

let arguments = CommandLine.arguments.dropFirst()

if arguments.contains("--version") {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    print("symdesk version \(version)")
    exit(0)
}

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

SymDeskApp.main()
