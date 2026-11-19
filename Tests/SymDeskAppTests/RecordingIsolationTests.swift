import XCTest

/// Structural guard for the recording consent rule: the only way into a running
/// capture is the consent confirmation in the UI. These tests read the source
/// tree relative to this file; they fail if an external trigger entry point is
/// added to the macOS app, if the Desktop core links the capture module, or if
/// the recorder's start/confirm calls are used outside the recording folder and
/// the Meetings screen.
///
/// At the time of writing none of the forbidden patterns exists anywhere in the
/// macOS sources, so the rules are not scoped down.
final class RecordingIsolationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let appSources = root.appending(path: "Sources/SymDeskApp", directoryHint: .isDirectory)
    private static let coreSources = root.appending(path: "Sources/SymDeskCore", directoryHint: .isDirectory)
    private static let meetFolder = appSources.appending(path: "Meet", directoryHint: .isDirectory)

    /// Entry points through which another process, script or system service could
    /// reach the app. Matched as plain substrings.
    private static let externalTriggers = [
        "onOpenURL", "AppIntent", "NSAppleScript", "NSXPCConnection",
        "DistributedNotificationCenter", "NSServices", "CFBundleURLTypes",
    ]

    /// The calls that move the recorder toward a capture.
    private static let startCalls = ["initiateRecording", "confirmConsent"]

    private func files(under directory: URL, extensions: Set<String>) throws -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys),
            "cannot read \(directory.path)")
        var result: [URL] = []
        for case let url as URL in enumerator where extensions.contains(url.pathExtension) {
            result.append(url)
        }
        XCTAssertFalse(result.isEmpty, "no files found under \(directory.path): wrong layout?")
        return result.sorted { $0.path < $1.path }
    }

    private func relative(_ url: URL) -> String {
        String(url.path.dropFirst(Self.root.path.count + 1))
    }

    func testNoExternalTriggerEntryPointInMacOSSourcesOrInfoPlist() throws {
        let macFiles =
            try files(under: Self.appSources, extensions: ["swift", "plist"])
            + files(under: Self.coreSources, extensions: ["swift"])
        var hits: [String] = []
        for url in macFiles {
            let text = try String(contentsOf: url, encoding: .utf8)
            for pattern in Self.externalTriggers where text.contains(pattern) {
                hits.append("\(relative(url)): \(pattern)")
            }
        }
        XCTAssertEqual(hits, [], "external trigger entry points are forbidden for recording")
    }

    func testNoAppleEventsOrURLSchemeDeclarationsInEntitlements() throws {
        let entitlements = try files(under: Self.appSources, extensions: ["entitlements"])
        for url in entitlements {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("com.apple.security.automation.apple-events"), relative(url))
            XCTAssertFalse(text.contains("com.apple.security.app-sandbox"), "no sandbox is a decision: \(relative(url))")
        }
    }

    func testDeskCoreDoesNotImportTheCaptureModule() throws {
        for url in try files(under: Self.coreSources, extensions: ["swift"]) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for module in ["SymMeetCapture", "SymDictationCore"] {
                XCTAssertFalse(
                    text.contains("import \(module)"), "\(relative(url)) must not import \(module)")
            }
        }
    }

    func testMeetModulesAreImportedOnlyInsideTheMeetFolder() throws {
        let modules = ["SymMeetCapture", "SymMeetCore", "SymDictationCore", "SymMeetParakeet", "SymMeetWhisperKit"]
        for url in try files(under: Self.appSources, extensions: ["swift"])
        where !url.path.hasPrefix(Self.meetFolder.path) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for module in modules {
                XCTAssertFalse(
                    text.contains("import \(module)"), "\(relative(url)) imports \(module) outside Meet/")
            }
        }
    }

    func testRecorderStartCallsAreReferencedOnlyByTheMeetFolder() throws {
        // Meet/ owns the recorder and its panel. Nothing else (menus, commands,
        // the app entry, other views) may begin the consent flow or confirm it.
        // The Meetings screen only reveals `RecordingPanel`, which lives in Meet/.
        for url in try files(under: Self.appSources, extensions: ["swift"])
        where !url.path.hasPrefix(Self.meetFolder.path) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for call in Self.startCalls {
                XCTAssertFalse(text.contains(call), "\(relative(url)) references \(call)")
            }
        }
    }

    func testConfirmConsentIsCalledFromOneButtonOnly() throws {
        var callers: [String] = []
        for url in try files(under: Self.meetFolder, extensions: ["swift"]) {
            let text = try String(contentsOf: url, encoding: .utf8)
            let count = text.components(separatedBy: ".confirmConsent(").count - 1
            if count > 0 { callers.append("\(relative(url)) x\(count)") }
        }
        XCTAssertEqual(callers, ["Sources/SymDeskApp/Meet/RecordingPanel.swift x1"])
    }

    func testTheMeetingsScreenDoesNotLaunchAnotherApp() throws {
        let url = Self.appSources.appending(path: "UI/MeetingsView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        for forbidden in ["dev.symaira.symmeet.agent", "openApplication", "urlForApplication"] {
            XCTAssertFalse(text.contains(forbidden), forbidden)
        }
    }
}
