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
        // The daemon can write an empty shell back at process exit, after
        // teardown. The gate harness asserts and removes any such shell after
        // the test process is gone; here we clear the suite and remove the
        // file so no values survive.
        for _ in 0..<20 where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
            if fm.fileExists(atPath: url.path) { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertFalse(fm.fileExists(atPath: url.path),
                       "\(domain) left a plist shell in the real Preferences directory",
                       file: file, line: line)
    }
}
