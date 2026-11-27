import Darwin
import Foundation
import XCTest

/// The XCTest host process still writes suite plists into the real user's
/// `~/Library/Preferences` even when HOME/CFFIXED_USER_HOME are isolated. Every
/// test suite here uses a unique throwaway domain, so teardown can remove that
/// one file and assert that nothing was left behind (M1).
enum TestPreferenceCleanup {
    static func removePlist(domain: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let fm = FileManager.default
        // HOME/CFFIXED_USER_HOME are isolated for the test process, but
        // cfprefsd still writes into the real account's Preferences directory.
        // Resolve that directory from the passwd database, not from HOME.
        guard let passwd = getpwuid(getuid()) else { return }
        let realHome = URL(fileURLWithPath: String(cString: passwd.pointee.pw_dir))
        let url = realHome.appendingPathComponent("Library/Preferences/\(domain).plist")
        if let keys = CFPreferencesCopyKeyList(
            domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) as? [String] {
            for key in keys {
                CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            CFPreferencesAppSynchronize(domain as CFString)
        }
        for _ in 0..<20 where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
            if fm.fileExists(atPath: url.path) { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertFalse(fm.fileExists(atPath: url.path),
                       "\(domain) left a plist shell in the real Preferences directory",
                       file: file, line: line)
    }
}
