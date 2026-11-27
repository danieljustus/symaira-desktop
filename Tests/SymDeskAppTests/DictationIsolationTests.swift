import XCTest

/// Structural guard for the dictation rule: no agent profile, tool, script or other app gains
/// dictation or text insertion. Dictation listens to the keyboard, writes the pasteboard and
/// posts key events, which an agent must never be able to reach. Now that the Meet agent's
/// process boundary is gone, this is enforced in code and in these tests:
///
/// - the engine types and every low-level capability (event taps, posting key events, the
///   Accessibility prompt) are referenced only inside `Sources/SymDeskApp/Dictation/`, never
///   from `SymDeskCore` and never from any other folder, present or future (an Agents or
///   Credentials folder included: every folder but `Dictation/` is scanned);
/// - only the settings section and the menu bar section switch it, only the app resumes it, and
///   resuming never prompts;
/// - no external trigger entry point exists (`RecordingIsolationTests` scans the whole app,
///   Dictation folder included) and no MCP or CLI source (every crate) names dictation;
/// - the on/off preference is a plain `UserDefaults` boolean, so its type and key are named
///   outside the folder only at the places listed here, with exact counts. Another process
///   running as the user can still `defaults write` it; that is a documented residual risk
///   (docs/meet-recording-screens.md), not something code in the app can prevent. The app
///   never copies the switch from another domain (`DictationMigrationTests`);
/// - key events other processes post cannot start a dictation (`DictationHotkeyOriginTests`).
///   What that does and does not stop is written down in `HotkeyEventOrigin`; a process with
///   Accessibility could still forge a hardware-looking event.
///
/// Forbidden tokens are matched as whole identifiers in code with comments removed. The
/// detector has its own mutation test.
final class DictationIsolationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let appSources = root.appending(path: "Sources/SymDeskApp", directoryHint: .isDirectory)
    private static let coreSources = root.appending(path: "Sources/SymDeskCore", directoryHint: .isDirectory)
    private static let dictationFolder = appSources.appending(path: "Dictation", directoryHint: .isDirectory)

    /// The engine: starting, hosting and feeding dictation.
    static let engineTokens = [
        "DictationService", "DictationController", "DictationInserter", "DictationMicRecorder",
        "DictationPanelPresenter", "DictationEngineLoader", "DictationTapFactory",
        "SystemDictationPermissions", "SystemDictationEnvironment", "GlobalHotkeyMonitor",
        "CGEventDictationKeyboard", "SystemDictationPasteboard", "DictationPasteboard",
        "DictationKeyboard", "DictationPipeline", "DictationHost",
    ]

    /// What dictation does to the system: key taps, key events, Accessibility actions.
    static let capabilityTokens = [
        "CGEvent", "CGEventSource", "CGEventTapCreate", "CGEventPost", "CGEventTapEnable",
        "tapCreate", "tapEnable", "keyboardSetUnicodeString", "postPaste", "AXUIElementCreateSystemWide",
        "AXUIElementPostKeyboardEvent", "AXUIElementSetAttributeValue", "AXIsProcessTrustedWithOptions",
        "AXTrustedCheckOptionPrompt", "IsSecureEventInputEnabled", "NSPasteboardItem",
    ]

    /// The dictation state: its preference type, its keys and the migration that fills them.
    /// Naming these outside `Dictation/` is how a second place would end up switching it on.
    static let stateTokens = [
        "DictationSettings", "DictationPreferenceKey", "DictationMigration",
        "LegacyPreferencesReading", "CFLegacyPreferencesReader",
    ]

    /// Where the tokens above may appear outside the folder, with the exact number of uses.
    static let allowedStateUses: [String: [String: Int]] = [
        // `RecordingHost.dictationEnabled` reads the switch for the lifecycle.
        "Sources/SymDeskApp/Meet/AppLifecycle.swift": ["DictationPreferenceKey": 1],
        // The menu bar item follows the switch (`@AppStorage`, read only).
        "Sources/SymDeskApp/SymDeskApp.swift": ["DictationPreferenceKey": 1],
        // The new bundle-ID migration excludes the dictation marker from the
        // one-time defaults copy; it still names the key only through the type.
        "Sources/SymDeskApp/AppIdentityMigration.swift": ["DictationPreferenceKey": 1],
        // The migration runs here, before any SwiftUI body can read the keys.
        "Sources/SymDeskApp/main.swift": ["DictationMigration": 1],
    ]

    /// Where the host may be named outside the folder, with the exact number of uses.
    static let allowedHostUses: [String: Int] = [
        // Created and resumed at launch.
        "Sources/SymDeskApp/SymDeskApp.swift": 1,
        // Shut down when the app quits, so a pending clipboard restore is not lost.
        "Sources/SymDeskApp/Meet/AppLifecycle.swift": 1,
    ]

    /// Number of whole-identifier uses of `token` in code with comments removed.
    static func occurrences(of token: String, in text: String) -> Int {
        let code = RecordingIsolationTests.stripComments(text)
        let pattern = #"(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: token)
            + #"(?![A-Za-z0-9_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return regex.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
    }

    /// A `"dictation.…"` string literal, in code with comments removed.
    static func dictationKeyLiterals(in text: String) -> Int {
        let code = RecordingIsolationTests.stripComments(text)
        return code.components(separatedBy: "\"dictation.").count - 1
    }

    /// Whole-identifier hits of `tokens` in code with comments removed.
    static func hits(of tokens: [String], in text: String) -> [String] {
        let code = RecordingIsolationTests.stripComments(text)
        return tokens.filter { token in
            let pattern = #"(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: token)
                + #"(?![A-Za-z0-9_])"#
            return code.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func files(under directory: URL, extensions: Set<String>) throws -> [URL] {
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]),
            "cannot read \(directory.path)")
        var result: [URL] = []
        for case let url as URL in enumerator where extensions.contains(url.pathExtension) {
            result.append(url)
        }
        XCTAssertFalse(result.isEmpty, "no files under \(directory.path): wrong layout?")
        return result.sorted { $0.path < $1.path }
    }

    private func relative(_ url: URL) -> String {
        String(url.path.dropFirst(Self.root.path.count + 1))
    }

    private func isInDictationFolder(_ url: URL) -> Bool {
        url.path.hasPrefix(Self.dictationFolder.path + "/")
    }

    private func text(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// Every Swift file of the app outside `Dictation/`, then every file of the core.
    private func filesOutsideDictation() throws -> [URL] {
        try files(under: Self.appSources, extensions: ["swift"]).filter { !isInDictationFolder($0) }
            + files(under: Self.coreSources, extensions: ["swift"])
    }

    // MARK: - Where the capabilities live

    func testTheEngineAndTheLowLevelCapabilitiesLiveOnlyInTheDictationFolder() throws {
        // The app entry names the host to resume it, the lifecycle to shut it down (the counts
        // are pinned in `testTheHostIsNamedOnlyByTheAppEntryAndTheLifecycle`).
        let hostAllowed = Set(Self.allowedHostUses.keys)
        var violations: [String] = []
        for url in try filesOutsideDictation() {
            let source = try text(url)
            for hit in Self.hits(of: Self.engineTokens, in: source) {
                if hit == "DictationHost", hostAllowed.contains(relative(url)) { continue }
                violations.append("\(relative(url)): \(hit)")
            }
            for hit in Self.hits(of: Self.capabilityTokens, in: source) {
                violations.append("\(relative(url)): \(hit)")
            }
        }
        XCTAssertEqual(violations, [], "dictation capabilities outside Sources/SymDeskApp/Dictation/")
    }

    func testTheScanCoversTheDictationFolderAndFutureFolders() throws {
        let dictation = try files(under: Self.dictationFolder, extensions: ["swift"]).map { relative($0) }
        for name in ["DictationService", "GlobalHotkeyMonitor", "DictationSystemAdapters", "DictationMicRecorder"] {
            XCTAssertTrue(dictation.contains("Sources/SymDeskApp/Dictation/\(name).swift"), name)
        }
        // Everything else is scanned as a whole tree, so a new folder is covered the day it
        // appears. Name the ones the product plans, so a rename of this test is noticed.
        let others = try filesOutsideDictation().map { relative($0) }
        XCTAssertTrue(others.contains("Sources/SymDeskApp/SymDeskApp.swift"))
        XCTAssertTrue(others.contains { $0.hasPrefix("Sources/SymDeskCore/") })
        XCTAssertFalse(others.contains { $0.contains("/Dictation/") })
    }

    /// The core has no UI: it must not write the pasteboard either, and must not know the
    /// dictation engine's libraries (`RecordingIsolationTests` covers the capture module).
    func testDeskCoreHasNoPasteboardAndNoDictationLibrary() throws {
        for url in try files(under: Self.coreSources, extensions: ["swift"]) {
            let source = try text(url)
            XCTAssertEqual(Self.hits(of: ["NSPasteboard", "NSEvent", "AXUIElement"], in: source), [], relative(url))
            XCTAssertFalse(source.contains("import SymDictationCore"), relative(url))
            XCTAssertFalse(source.lowercased().contains("dictation"), "\(relative(url)) names dictation")
        }
    }

    func testCarbonAndApplicationServicesAreImportedOnlyByDictation() throws {
        // Carbon (secure input) and ApplicationServices (Accessibility) are dictation's.
        for url in try filesOutsideDictation() {
            let source = try text(url)
            XCTAssertFalse(source.contains("import Carbon"), relative(url))
            XCTAssertFalse(source.contains("import ApplicationServices"), relative(url))
        }
    }

    func testTheHostIsNamedOnlyByTheAppEntryAndTheLifecycle() throws {
        var uses: [String: Int] = [:]
        for url in try filesOutsideDictation() {
            let count = Self.occurrences(of: "DictationHost", in: try text(url))
            if count > 0 { uses[relative(url)] = count }
        }
        XCTAssertEqual(uses, Self.allowedHostUses)
    }

    /// The preference type, its keys and the migration are named outside `Dictation/` only
    /// at the listed places. A second reader or writer of `dictation.enabled` would show up here.
    func testTheDictationSwitchAndItsKeysAreNamedOnlyWhereListed() throws {
        var uses: [String: [String: Int]] = [:]
        for url in try filesOutsideDictation() {
            let source = try text(url)
            for token in Self.stateTokens {
                let count = Self.occurrences(of: token, in: source)
                if count > 0 { uses[relative(url), default: [:]][token] = count }
            }
        }
        XCTAssertEqual(uses, Self.allowedStateUses)
    }

    func testNoDictationKeyIsSpelledAsAStringOutsideTheFolder() throws {
        var literals: [String] = []
        for url in try filesOutsideDictation() {
            let count = Self.dictationKeyLiterals(in: try text(url))
            if count > 0 { literals.append("\(relative(url)) x\(count)") }
        }
        XCTAssertEqual(literals, [], "use DictationPreferenceKey, and only where Self.allowedStateUses lists it")
    }

    func testTheStateDetectorSeesAWriteOfTheSwitchAndIgnoresComments() {
        let leaks = [
            #"UserDefaults.standard.set(true, forKey: "dictation.enabled")"#,
            #"@AppStorage("dictation.enabled") var on = false"#,
            "let s = DictationSettings(defaults: .standard)",
            "DictationPreferenceKey.enabled",
            "DictationMigration.migrateIfNeeded()",
            "let r: some LegacyPreferencesReading = CFLegacyPreferencesReader()",
        ]
        for snippet in leaks {
            let found =
                Self.dictationKeyLiterals(in: snippet)
                + Self.stateTokens.reduce(0) { $0 + Self.occurrences(of: $1, in: snippet) }
            XCTAssertGreaterThan(found, 0, "not detected: \(snippet)")
        }
        let prose = """
            // DictationSettings and "dictation.enabled" are named only inside Dictation/.
            /* DictationMigration runs from main.swift */
            func dictationLike() {}
            let x = MyDictationSettingsX()
            """
        XCTAssertEqual(Self.dictationKeyLiterals(in: prose), 0)
        XCTAssertEqual(Self.stateTokens.reduce(0) { $0 + Self.occurrences(of: $1, in: prose) }, 0)
    }

    // MARK: - Ordering of the migration

    /// The migration copies the agent's preferences before any SwiftUI body can read them: it
    /// runs from `main.swift`, before `SymDeskApp.main()` creates the `App` value and its
    /// `@AppStorage` properties. `DictationHost.init` calls it again; the marker makes that a no-op.
    func testTheMigrationRunsBeforeTheAppIsCreated() throws {
        let main = RecordingIsolationTests.stripComments(
            try text(Self.appSources.appending(path: "main.swift")))
        let migrate = try XCTUnwrap(main.range(of: "DictationMigration.migrateIfNeeded("))
        let launch = try XCTUnwrap(main.range(of: "SymDeskApp.main()"))
        XCTAssertLessThan(migrate.lowerBound, launch.lowerBound, "migrate first, then start the app")
        XCTAssertEqual(main.components(separatedBy: "SymDeskApp.main()").count - 1, 1)

        // The `--version` path exits before any of it.
        let version = try XCTUnwrap(main.range(of: "exit(0)"))
        XCTAssertLessThan(version.lowerBound, migrate.lowerBound)

        // The app type is not an entry point of its own: nothing else can start it earlier.
        let app = RecordingIsolationTests.stripComments(
            try text(Self.appSources.appending(path: "SymDeskApp.swift")))
        XCTAssertFalse(app.contains("@main"), "SymDeskApp is started from main.swift")
        XCTAssertFalse(app.contains("static func main"))
        let host = RecordingIsolationTests.stripComments(
            try text(Self.dictationFolder.appending(path: "DictationHost.swift")))
        XCTAssertTrue(host.contains("DictationMigration.migrateIfNeeded("), "idempotent second call")
    }

    func testTheSettingsTabKeyIsSpelledOnce() throws {
        var literals: [String] = []
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            let count = code.components(separatedBy: "\"settings.selectedTab\"").count - 1
            if count > 0 { literals.append("\(relative(url)) x\(count)") }
        }
        XCTAssertEqual(literals, ["Sources/SymDeskApp/UI/DeskSettingsView.swift x1"])
    }

    func testTheLifecycleShutsDictationDownWhenTheAppQuits() throws {
        let code = RecordingIsolationTests.stripComments(
            try text(Self.appSources.appending(path: "Meet/AppLifecycle.swift")))
        let begin = try XCTUnwrap(code.range(of: "func applicationWillTerminate("))
        XCTAssertTrue(code[begin.lowerBound...].contains("DictationHost.shared.shutdown()"))
    }

    // MARK: - Who may switch it on

    func testOnlyTheSettingsSectionAndTheMenuSectionSwitchDictation() throws {
        var callers: [String] = []
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            let count = code.components(separatedBy: ".setEnabled(").count - 1
            if count > 0 { callers.append("\(relative(url)) x\(count)") }
        }
        XCTAssertEqual(
            callers,
            [
                "Sources/SymDeskApp/Dictation/DictationMenuSection.swift x1",
                "Sources/SymDeskApp/Dictation/DictationSettingsSection.swift x2",
            ])

        // The menu bar item only turns it OFF; turning it on goes through Settings.
        let menu = RecordingIsolationTests.stripComments(
            try text(Self.dictationFolder.appending(path: "DictationMenuSection.swift")))
        XCTAssertTrue(menu.contains("service.setEnabled(false)"))
        XCTAssertFalse(menu.contains("setEnabled(true)"))

        // Settings: one enable, behind the confirmation dialog (ACTION-3, no sheet for a single
        // switch: ACTION-6), and one disable.
        let section = RecordingIsolationTests.stripComments(
            try text(Self.dictationFolder.appending(path: "DictationSettingsSection.swift")))
        XCTAssertEqual(section.components(separatedBy: "setEnabled(true)").count - 1, 1)
        XCTAssertEqual(section.components(separatedBy: "setEnabled(false)").count - 1, 1)
        XCTAssertFalse(section.contains(".sheet("), "a single switch is not a sheet (ACTION-6)")
        let confirm = try XCTUnwrap(section.range(of: ".confirmationDialog("))
        let enable = try XCTUnwrap(section.range(of: "setEnabled(true)"))
        XCTAssertGreaterThan(enable.lowerBound, confirm.lowerBound, "enabling is inside the confirmation")
        XCTAssertTrue(section.contains("Button(\"Enable Dictation\")"), "the button repeats the verb (ACTION-3)")
        XCTAssertTrue(section.contains("role: .cancel"))
    }

    func testOnlyTheAppEntryResumesDictationAndResumingNeverPrompts() throws {
        var callers: [String] = []
        for url in try files(under: Self.appSources, extensions: ["swift"]) where !isInDictationFolder(url) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            let count = code.components(separatedBy: "resumeIfEnabled(").count - 1
            if count > 0 { callers.append("\(relative(url)) x\(count)") }
        }
        XCTAssertEqual(callers, ["Sources/SymDeskApp/SymDeskApp.swift x1"])

        // Inside the folder, the resume path is prompt-free.
        let service = RecordingIsolationTests.stripComments(
            try text(Self.dictationFolder.appending(path: "DictationService.swift")))
        let begin = try XCTUnwrap(service.range(of: "func resumeIfEnabled() {"))
        let end = try XCTUnwrap(service.range(of: "func setEnabled(", range: begin.upperBound..<service.endIndex))
        let body = String(service[begin.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("prompting: false"), body)
        XCTAssertFalse(body.contains("prompting: true"), body)
        XCTAssertFalse(body.contains("requestMicrophone"), body)
        XCTAssertFalse(body.contains("requestAccessibility"), body)

        // The host's resume forwards to it and does nothing else.
        let host = RecordingIsolationTests.stripComments(
            try text(Self.dictationFolder.appending(path: "DictationHost.swift")))
        let hostBegin = try XCTUnwrap(host.range(of: "func resumeIfEnabled() {"))
        XCTAssertTrue(host[hostBegin.lowerBound...].contains("service.resumeIfEnabled()"))
    }

    /// Permission prompts exist in exactly the user-driven functions of the service.
    func testPermissionPromptsAreOnlyInUserDrivenServiceFunctions() throws {
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            let accessibilityPrompts = code.components(separatedBy: "AXIsProcessTrustedWithOptions(").count - 1
            if relative(url).hasSuffix("Dictation/DictationService.swift") {
                XCTAssertEqual(accessibilityPrompts, 1)
                let prompt = try XCTUnwrap(code.range(of: "AXIsProcessTrustedWithOptions("))
                let owner = try XCTUnwrap(code.range(of: "func requestAccessibility() {"))
                XCTAssertGreaterThan(prompt.lowerBound, owner.lowerBound)
            } else {
                XCTAssertEqual(accessibilityPrompts, 0, relative(url))
            }
        }
        // The launch path (`SymDeskApp.init`) holds the resume call and nothing that prompts.
        let app = RecordingIsolationTests.stripComments(
            try text(Self.appSources.appending(path: "SymDeskApp.swift")))
        let initBegin = try XCTUnwrap(app.range(of: "    init() {"))
        let initEnd = try XCTUnwrap(app.range(of: "    var body: some Scene", range: initBegin.upperBound..<app.endIndex))
        let initBody = String(app[initBegin.lowerBound..<initEnd.lowerBound])
        XCTAssertTrue(initBody.contains("DictationHost.shared.resumeIfEnabled()"))
        for forbidden in ["requestMicrophone", "requestAccessibility", "setEnabled", "requestPermission"] {
            XCTAssertFalse(initBody.contains(forbidden), forbidden)
        }
    }

    // MARK: - No other entry point

    func testNoMCPOrCLISourceNamesDictation() throws {
        // Every crate: the service crate carries the HTTP API.
        let crates = Self.root.appending(path: "crates", directoryHint: .isDirectory)
        let rustSources = try FileManager.default
            .contentsOfDirectory(at: crates, includingPropertiesForKeys: nil)
            .map { $0.appending(path: "src", directoryHint: .isDirectory) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.path < $1.path }
        let names = rustSources.map { $0.deletingLastPathComponent().lastPathComponent }
        for crate in ["symdesk-cli", "symroom-cli", "symdesk-service", "symdesk-core"] {
            XCTAssertTrue(names.contains(crate), "\(crate) is scanned: \(names)")
        }
        XCTAssertGreaterThanOrEqual(names.count, 10)
        for directory in rustSources {
            for url in try files(under: directory, extensions: ["rs", "json"]) {
                let source = try text(url).lowercased()
                for word in ["dictat", "keystroke", "type_text", "insert_text", "cgevent"] {
                    XCTAssertFalse(source.contains(word), "\(relative(url)) names \(word)")
                }
            }
        }
        // The retired Meet MCP server and `symmeet` program (D4) must not come back: no MCP, CLI or
        // automation path may start dictation, recording or processing.
        for retired in ["meet/Sources/SymMeetMCP", "meet/Sources/symmeet", "meet/Sources/SymMeetAgent"] {
            let url = Self.root.appending(path: retired, directoryHint: .isDirectory)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(retired) is retired")
        }
    }

    func testDictationNeverTalksToTheRecorderOrTheCoreAndViceVersa() throws {
        for url in try files(under: Self.dictationFolder, extensions: ["swift"]) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            XCTAssertEqual(
                Self.hits(of: ["MeetingRecorder", "RecordingHost", "RecordingPanel", "DeskCore"], in: code), [],
                relative(url))
            // Only the host looks at the vault configuration.
            let importsCore = code.contains("import SymDeskCore")
            XCTAssertEqual(importsCore, url.lastPathComponent == "DictationHost.swift", relative(url))
        }
        for url in try files(under: Self.appSources.appending(path: "Meet", directoryHint: .isDirectory), extensions: ["swift"]) {
            let code = RecordingIsolationTests.stripComments(try text(url))
            // The lifecycle shuts dictation down when the app quits (counted exactly in
            // `testTheHostIsNamedOnlyByTheAppEntryAndTheLifecycle`); it starts nothing.
            let allowed: Set<String> = Self.allowedHostUses[relative(url)] == nil ? [] : ["DictationHost"]
            let hits = Self.hits(of: Self.engineTokens + Self.capabilityTokens, in: code).filter {
                !allowed.contains($0)
            }
            XCTAssertEqual(hits, [], relative(url))
        }
    }

    /// The old agent is only looked up: never launched, quit, or deleted by the app.
    func testTheLegacyAgentNoticeNeverTerminatesOrRemovesAnything() throws {
        let url = Self.appSources.appending(path: "Meet/LegacyAgentNotice.swift")
        let hits = Self.hits(
            of: [
                "terminate", "forceTerminate", "removeItem", "trashItem", "openApplication",
                "launchApplication", "kill", "NSAppleScript", "Process",
            ], in: try text(url))
        XCTAssertEqual(hits, [])
    }

    // MARK: - The detector

    func testTheDetectorSeesEachCapabilityAndIgnoresComments() {
        let mutations: [(String, String)] = [
            ("let s = DictationService(settings: x)", "DictationService"),
            ("DictationHost.shared.service.setEnabled(true)", "DictationHost"),
            ("let t = GlobalHotkeyMonitor(hotkey: .fn)", "GlobalHotkeyMonitor"),
            ("let k = CGEventDictationKeyboard()", "CGEventDictationKeyboard"),
            ("let e = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)", "CGEvent"),
            ("CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: 0, callback: cb, userInfo: nil)", "tapCreate"),
            ("down.keyboardSetUnicodeString(stringLength: 1, unicodeString: u)", "keyboardSetUnicodeString"),
            ("try keyboard.postPaste()", "postPaste"),
            ("AXIsProcessTrustedWithOptions(options)", "AXIsProcessTrustedWithOptions"),
            ("let item = NSPasteboardItem()", "NSPasteboardItem"),
        ]
        for (snippet, expected) in mutations {
            XCTAssertTrue(
                Self.hits(of: Self.engineTokens + Self.capabilityTokens, in: snippet).contains(expected),
                "not detected: \(snippet)")
        }
        let prose = """
            // DictationService, CGEvent and postPaste live in Dictation/ only.
            /* GlobalHotkeyMonitor.tapCreate is never called from here */
            func startCapture() {}  // never DictationHost
            """
        XCTAssertEqual(Self.hits(of: Self.engineTokens + Self.capabilityTokens, in: prose), [])
        XCTAssertEqual(Self.hits(of: Self.engineTokens, in: "let MyDictationServiceX = 1"), [])
    }
}
