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

SymDeskApp.main()
