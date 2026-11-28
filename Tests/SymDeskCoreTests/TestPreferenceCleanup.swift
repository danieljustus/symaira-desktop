import Darwin
import Foundation
import XCTest

/// SymDeskCoreTests host the same real Preferences directory; clean the
/// throwaway suite plist after every test and assert it is gone (M1).
enum TestPreferenceCleanup {
    static func removePlist(domain: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        // Only the throwaway test domains may ever be removed (review M-f):
        // symaira.<suite>.<...>.<UUID>, never a real application domain.
        let pattern = #"^symaira\.(identity|first-launch|sheet|keychain)\.[a-z0-9.-]*[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$"#
        guard domain.range(of: pattern, options: .regularExpression) != nil else {
            XCTFail("refusing to remove non-test preference domain \(domain)", file: file, line: line)
            return
        }
        let fm = FileManager.default
        // cfprefsd writes to the real account even when the test process has
        // an isolated HOME; resolve that home from the passwd database.
        guard let passwd = getpwuid(getuid()) else { return }
        let realHome = URL(fileURLWithPath: String(cString: passwd.pointee.pw_dir))
        let url = realHome.appendingPathComponent("Library/Preferences/\(domain).plist")
        // cfprefsd can write an empty shell at process exit; the gate
        // harness asserts and removes it afterwards. Clear values and remove
        // the file here so nothing with values survives.
        for _ in 0..<20 where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
            if fm.fileExists(atPath: url.path) { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertFalse(fm.fileExists(atPath: url.path),
                       "\(domain) left a plist shell in the real Preferences directory",
                       file: file, line: line)
    }
}
