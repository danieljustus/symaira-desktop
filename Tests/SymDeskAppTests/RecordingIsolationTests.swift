import XCTest

/// Structural guard for the recording consent rule: the only way into a running
/// capture is the consent confirmation in the UI. These tests read the source
/// tree relative to this file; they fail if an external trigger entry point is
/// added to the macOS app, if the Desktop core links the capture module, or if
/// the recorder's start/confirm calls are used outside the recording folder and
/// the Meetings screen.
///
/// The forbidden tokens are matched on code with comments removed, whole
/// identifiers only, in the app sources, the Desktop core, every plist and
/// entitlements file of the app and `project.yml`. The detector has its own
/// mutation test.
final class RecordingIsolationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let appSources = root.appending(path: "Sources/SymDeskApp", directoryHint: .isDirectory)
    private static let coreSources = root.appending(path: "Sources/SymDeskCore", directoryHint: .isDirectory)
    private static let meetFolder = appSources.appending(path: "Meet", directoryHint: .isDirectory)
    private static let projectSpec = root.appending(path: "project.yml")

    /// Identifiers through which another process, script, intent or system
    /// service could reach the app. Matched as whole tokens in code with
    /// comments removed, never as prose.
    static let externalTriggerTokens = [
        // URL schemes, Handoff, App Intents, Shortcuts
        "onOpenURL", "onContinueUserActivity", "NSUserActivity", "NSUserActivityTypes",
        "handlesExternalEvents", "AppIntent", "AppIntentsPackage", "AppShortcutsProvider",
        "CFBundleURLTypes", "CFBundleURLSchemes", "INFOPLIST_KEY_CFBundleURLTypes",
        // Apple Events and scripting
        "NSAppleEventManager", "NSAppleScript", "OSAScript", "NSAppleEventDescriptor",
        "NSScriptCommand", "OSAScriptingDefinition", "NSAppleScriptEnabled",
        // XPC, ports, notifications, services
        "NSXPCConnection", "NSXPCListener", "NSXPCListenerEndpoint", "xpc_connection_create",
        "xpc_connection_create_mach_service", "CFMessagePort", "CFMessagePortCreateLocal",
        "NSMachPort", "NSMessagePort", "DistributedNotificationCenter",
        "CFNotificationCenterGetDarwinNotifyCenter", "notify_register_dispatch",
        "notify_register_check", "notify_register_mach_port", "notify_register_file_descriptor",
        "NSServices", "NSRegisterServicesProvider", "NSSharingServiceDelegate",
    ]

    /// `NSApplicationDelegate` methods that receive external requests: files,
    /// URLs, user activities, handoff. A delegate method in the app must not be
    /// one of them.
    static let externalDelegateMethodPattern =
        #"func\s+application\s*\([^)]*\b(open|openFile|openFiles|openFileWithoutUI|openTempFile|continue|willContinueUserActivityWithType|handlerFor|didReceiveRemoteNotification|handle|userDidAcceptCloudKitShareWith)\b"#

    /// Code with `//` and `/* */` comments removed, so a comment that talks
    /// about a URL scheme is not mistaken for one.
    static func stripComments(_ text: String) -> String {
        var result = text.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: #"(?m)^\s*//.*$|(?<=\s)//.*$"#, with: "", options: .regularExpression)
        return result
    }

    /// Every forbidden token or delegate method found in `text`.
    static func externalTriggerHits(in text: String) -> [String] {
        let code = stripComments(text)
        var hits: [String] = []
        for token in externalTriggerTokens {
            let pattern = #"(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: token)
                + #"(?![A-Za-z0-9_])"#
            if code.range(of: pattern, options: .regularExpression) != nil { hits.append(token) }
        }
        if code.range(of: externalDelegateMethodPattern, options: .regularExpression) != nil {
            hits.append("application(_:open/continue/handle…)")
        }
        return hits
    }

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

    func testNoExternalTriggerEntryPointInMacOSSourcesPlistsOrProjectSpec() throws {
        let macFiles =
            try files(under: Self.appSources, extensions: ["swift", "plist", "entitlements"])
            + files(under: Self.coreSources, extensions: ["swift"])
            + [Self.projectSpec]
        var hits: [String] = []
        for url in macFiles {
            let text = try String(contentsOf: url, encoding: .utf8)
            for hit in Self.externalTriggerHits(in: text) {
                hits.append("\(relative(url)): \(hit)")
            }
        }
        XCTAssertEqual(hits, [], "external trigger entry points are forbidden for recording")
    }

    /// The scan above covers the plist the app is really built with.
    func testTheScannedInfoPlistIsTheOneTheBuildUses() throws {
        let spec = try String(contentsOf: Self.projectSpec, encoding: .utf8)
        XCTAssertTrue(spec.contains("INFOPLIST_FILE: Sources/SymDeskApp/Info.plist"))
        XCTAssertTrue(spec.contains("CODE_SIGN_ENTITLEMENTS: Sources/SymDeskApp/SymDesk.entitlements"))
        let plists = try files(under: Self.appSources, extensions: ["plist"])
        XCTAssertEqual(plists.map { relative($0) }, ["Sources/SymDeskApp/Info.plist"])
    }

    /// Mutation check of the detector itself: each way in must be seen, and
    /// prose in a comment must not be.
    func testTheDetectorSeesEachEntryPointAndIgnoresComments() {
        let mutations: [(String, String)] = [
            (".onOpenURL { _ in }", "onOpenURL"),
            (".onContinueUserActivity(\"x\") { _ in }", "onContinueUserActivity"),
            ("let a = NSUserActivity(activityType: \"x\")", "NSUserActivity"),
            ("NSAppleEventManager.shared().setEventHandler(a, andSelector: b, forEventClass: 1, andEventID: 2)", "NSAppleEventManager"),
            ("let l = NSXPCListener.service()", "NSXPCListener"),
            ("notify_register_dispatch(\"x\", &t, q) { _ in }", "notify_register_dispatch"),
            ("CFNotificationCenterGetDarwinNotifyCenter()", "CFNotificationCenterGetDarwinNotifyCenter"),
            ("<key>CFBundleURLTypes</key>", "CFBundleURLTypes"),
            ("    properties:\n      CFBundleURLTypes: []", "CFBundleURLTypes"),
            ("func application(_ application: NSApplication, open urls: [URL]) {}", "application(_:open/continue/handle…)"),
            ("func application(\n    _ app: NSApplication,\n    continue userActivity: NSUserActivity,\n    restorationHandler: ([NSUserActivityRestoring]) -> Void) -> Bool { true }", "application(_:open/continue/handle…)"),
        ]
        for (snippet, expected) in mutations {
            XCTAssertTrue(
                Self.externalTriggerHits(in: snippet).contains(expected),
                "not detected: \(snippet)")
        }
        let prose = """
            // URL scheme, intent, script, XPC, NSXPCConnection, notify_register_dispatch.
            /* onOpenURL and CFBundleURLTypes are forbidden */
            func startCapture() {}  // never from application(_:open:)
            """
        XCTAssertEqual(Self.externalTriggerHits(in: prose), [])
        XCTAssertEqual(Self.externalTriggerHits(in: "let notNSXPCConnectionX = 1"), [])
    }

    func testNoAppleEventsOrSandboxDeclarationsInEntitlements() throws {
        let entitlements = try files(under: Self.appSources, extensions: ["entitlements"])
        for url in entitlements {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("com.apple.security.automation.apple-events"), relative(url))
            XCTAssertFalse(text.contains("com.apple.security.app-sandbox"), "no sandbox is a decision: \(relative(url))")
        }
    }

    /// The app's own command line is `--version` only; nothing else reads
    /// arguments that a script could pass to start a recording.
    func testOnlyMainSwiftReadsCommandLineArgumentsAndOnlyForVersion() throws {
        var readers: [String] = []
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let code = Self.stripComments(try String(contentsOf: url, encoding: .utf8))
            if code.contains("CommandLine") || code.contains("processInfo.arguments") {
                readers.append(relative(url))
            }
        }
        XCTAssertEqual(readers, ["Sources/SymDeskApp/main.swift"])

        let main = Self.stripComments(
            try String(contentsOf: Self.appSources.appending(path: "main.swift"), encoding: .utf8))
        // Odd-numbered pieces between quotes are the string literals.
        let flags = main.components(separatedBy: "\"").enumerated()
            .filter { $0.offset % 2 == 1 && $0.element.hasPrefix("--") }.map(\.element)
        XCTAssertEqual(flags, ["--version"])
    }

    /// `session.start` is reached from `confirmConsent` and nowhere else, and
    /// the session is created in that method only.
    func testTheCaptureSessionIsCreatedAndStartedOnlyInsideConfirmConsent() throws {
        let recorder = try String(
            contentsOf: Self.meetFolder.appending(path: "MeetingRecorder.swift"), encoding: .utf8)
        let code = Self.stripComments(recorder)
        let confirmStart = try XCTUnwrap(code.range(of: "func confirmConsent("))
        // The protocol declares `pause()` earlier; the next method is the one after.
        let confirmEnd = try XCTUnwrap(
            code.range(of: "func pause() async {", range: confirmStart.upperBound..<code.endIndex))
        let confirmBody = String(code[confirmStart.lowerBound..<confirmEnd.lowerBound])

        for call in ["makeSession()", ".start(configuration:"] {
            let total = code.components(separatedBy: call).count - 1
            let inConfirm = confirmBody.components(separatedBy: call).count - 1
            // The live session wraps `.start(configuration:` once more.
            let expectedTotal = call == "makeSession()" ? 1 : 2
            XCTAssertEqual(total, expectedTotal, "\(call) in MeetingRecorder.swift")
            XCTAssertEqual(inConfirm, 1, "\(call) must be in confirmConsent")
        }
        for url in try files(under: Self.appSources, extensions: ["swift"])
        where url.lastPathComponent != "MeetingRecorder.swift" {
            let text = Self.stripComments(try String(contentsOf: url, encoding: .utf8))
            XCTAssertFalse(text.contains("makeSession()"), relative(url))
            XCTAssertFalse(text.contains(".start(configuration:"), relative(url))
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

    /// The Meet libraries are linked into the app for two features that need them, and only
    /// those two folders may import them: `Meet/` (recording) and `Dictation/` (dictation).
    func testMeetModulesAreImportedOnlyInsideTheMeetAndDictationFolders() throws {
        let modules = ["SymMeetCapture", "SymMeetCore", "SymDictationCore", "SymMeetParakeet", "SymMeetWhisperKit"]
        let dictationFolder = Self.appSources.appending(path: "Dictation", directoryHint: .isDirectory)
        for url in try files(under: Self.appSources, extensions: ["swift"])
        where !url.path.hasPrefix(Self.meetFolder.path) && !url.path.hasPrefix(dictationFolder.path) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for module in modules {
                XCTAssertFalse(
                    text.contains("import \(module)"),
                    "\(relative(url)) imports \(module) outside Meet/ and Dictation/")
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
