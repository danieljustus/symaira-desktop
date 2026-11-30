import Foundation

/// Throwaway preference-domain names for tests.
///
/// `UserDefaults(suiteName:)` and `CFPreferencesSetValue` both flush their
/// plist through cfprefsd at process exit. A plain reverse-DNS suite name
/// therefore leaves files in the real user's `~/Library/Preferences` even
/// when the plist is removed during teardown (issue #1422). An absolute path
/// under the system temp directory is a real domain on macOS; verified by
/// probe, its plist is written in that owned directory instead.
enum IsolatedDefaults {
    static func domain(_ label: String) -> String {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "symaira-test-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appending(path: "prefs").path
    }
}
