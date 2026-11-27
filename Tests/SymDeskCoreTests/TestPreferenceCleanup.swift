import Darwin
import Foundation
import XCTest

/// SymDeskCoreTests host the same real Preferences directory; clean the
/// throwaway suite plist after every test and assert it is gone (M1).
enum TestPreferenceCleanup {
    static func removePlist(domain: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let fm = FileManager.default
        // cfprefsd writes to the real account even when the test process has
        // an isolated HOME; resolve that home from the passwd database.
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
