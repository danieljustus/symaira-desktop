import XCTest

/// Structural guard for the agent-facing boundary inside the one app
/// (`docs/one-app/navigation.md` section 7, module plan A2.2).
///
/// The Agents area and its host code (`Shell/`, and later `Agents/` and
/// `Credentials/`) are the part of the app that administers agent access.
/// They must not be able to reach what only the human at the keyboard may do:
/// recording, dictation and text insertion, and they must not call the
/// `symdesk` core. The other direction holds too: Workspace code depends on
/// the Agents area only through its visibility, never on its state, client or
/// probe. Both checks read the source tree relative to this file, match whole
/// identifiers in code with comments removed, and have a mutation test of
/// their own.
///
/// Not covered here: the byte equality of the `symbrain` and `symdesk` MCP tool
/// lists. A2.2 touches no MCP code (no file under `crates/`, `brain/rust` or
/// `cmd/`), which the package check `git diff --stat` shows; a tool-list
/// snapshot belongs to the package that changes a tool list.
final class AgentBoundaryTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let appSources = root.appending(path: "Sources/SymDeskApp", directoryHint: .isDirectory)

    /// Folders whose code belongs to the agent-facing side. `Shell/` hosts the
    /// area switcher, the probe and the Settings page; `Agents/` holds the pages
    /// (A2.3); `Credentials/` arrives with A4 and is scanned as soon as it exists.
    private static let agentFolders = ["Shell", "Agents", "Credentials"]

    /// Modules that carry recording and dictation.
    static let captureModules = [
        "SymDictationCore", "SymMeetCapture", "SymMeetCore", "SymMeetParakeet", "SymMeetWhisperKit",
    ]

    /// The recording and dictation entry points of the app target, and the
    /// system calls dictation uses to insert text.
    static let humanOnlyTokens =
        DictationIsolationTests.engineTokens + DictationIsolationTests.capabilityTokens
        + DictationIsolationTests.stateTokens + [
            "RecordingHost", "RecordingActivity", "MeetingRecorder", "MeetingRecordingMenu",
            "initiateRecording", "confirmConsent", "AppLifecycleDelegate", "MeetPreferenceKey",
        ]

    /// The `symdesk` core: the Agents side talks to `symbrain` only.
    static let coreTokens = ["DeskCore", "SymDeskCore"]

    /// What Workspace code must not know about: the Agents client and probe.
    static let agentInternals = [
        "SymBrainCore", "SymBrainClient", "BrainConnection", "AppStatus", "AgentsProbe",
        "AgentsAreaMode", "AgentsPreferenceKey", "BrainDoctorReport", "VaultClient",
        "MemoryClient", "SkillsClient",
    ]

    /// The one type through which Workspace code reads Agents visibility, and
    /// the Workspace files that may name it.
    static let visibilityToken = "AgentsAreaState"
    static let visibilityUsers: Set<String> = [
        "ContentView.swift", "SymDeskApp.swift",
    ]

    /// The host files that mount the Agents area (the window and the app scene
    /// with its commands) and the types of the `Agents/` folder they may name.
    /// Every other Workspace file names none of them.
    static let mountUsers: Set<String> = ["ContentView.swift", "SymDeskApp.swift"]
    static let mountTypes: Set<String> = [
        "AgentsDestination", "AgentsSidebarView", "AgentsAreaContent",
    ]

    /// The top-level type names declared in `text` (nested types such as
    /// `CodingKeys` are not part of the boundary).
    static func declaredTypes(in text: String) -> Set<String> {
        let code = RecordingIsolationTests.stripComments(text)
        // Attributes may sit on the same line or on their own line before the
        // modifiers (`@MainActor` / `final class X`, review M7).
        let pattern = #"(?m)^(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*(?:private |fileprivate |final |public |internal |open )*(?:struct|class|enum|protocol|actor) ([A-Z][A-Za-z0-9_]*)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(code.startIndex..., in: code)
        return Set(
            regex.matches(in: code, range: range).compactMap { match in
                Range(match.range(at: 1), in: code).map { String(code[$0]) }
            })
    }

    static func hits(of tokens: [String], in text: String) -> [String] {
        let code = RecordingIsolationTests.stripComments(text)
        return tokens.filter { token in
            let pattern = #"(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: token)
                + #"(?![A-Za-z0-9_])"#
            return code.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func swiftFiles(under directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    private func relativePath(_ url: URL) -> String {
        String(url.path.dropFirst(Self.appSources.path.count + 1))
    }

    private func agentFiles() throws -> [URL] {
        try Self.agentFolders.flatMap {
            try swiftFiles(under: Self.appSources.appending(path: $0, directoryHint: .isDirectory))
        }
    }

    private func workspaceFiles() throws -> [URL] {
        let agentRoots = Self.agentFolders.map { Self.appSources.appending(path: $0).path + "/" }
        return try swiftFiles(under: Self.appSources).filter { url in
            !agentRoots.contains { url.path.hasPrefix($0) }
        }
    }

    // MARK: - Agents side cannot reach the human-only side

    func testTheAgentSideHasSourcesToScan() throws {
        let shell = try swiftFiles(
            under: Self.appSources.appending(path: "Shell", directoryHint: .isDirectory))
        XCTAssertFalse(shell.isEmpty, "the guard must not pass because it scanned nothing")
    }

    func testAgentSideCodeDoesNotImportOrNameRecordingDictationOrInsertion() throws {
        for file in try agentFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(
                Self.hits(of: Self.captureModules, in: text), [],
                "\(relativePath(file)) imports a capture module")
            XCTAssertEqual(
                Self.hits(of: Self.humanOnlyTokens, in: text), [],
                "\(relativePath(file)) names a recording, dictation or insertion API")
        }
    }

    func testAgentSideCodeDoesNotCallTheSymdeskCore() throws {
        for file in try agentFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(
                Self.hits(of: Self.coreTokens, in: text), [],
                "\(relativePath(file)) reaches the symdesk core")
        }
    }

    // MARK: - Workspace does not depend on Agents state

    func testWorkspaceCodeNeverNamesTheAgentsClientOrProbe() throws {
        for file in try workspaceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            // D1-D8 made the app scene own the credential lifecycle, so
            // SymDeskApp.swift imports the shared core for VaultPromptLifetime
            // and VaultCopyRecovery. That is a host duty, not Agents state:
            // keep every other Agents-internal token forbidden there.
            var tokens = Self.agentInternals
            if relativePath(file) == "SymDeskApp.swift" {
                tokens.removeAll { $0 == "SymBrainCore" }
            }
            XCTAssertEqual(
                Self.hits(of: tokens, in: text), [],
                "\(relativePath(file)) depends on Agents internals")
        }
    }

    /// The visibility seam is read in the shell host and the app scene only.
    func testWorkspaceReadsAgentsStateOnlyThroughTheVisibilityType() throws {
        var users: Set<String> = []
        for file in try workspaceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            if !Self.hits(of: [Self.visibilityToken], in: text).isEmpty {
                users.insert(relativePath(file))
            }
        }
        XCTAssertTrue(
            users.isSubset(of: Self.visibilityUsers),
            "unexpected users of \(Self.visibilityToken): \(users.subtracting(Self.visibilityUsers).sorted())")
        // The Workspace pages never see it: that is what "no dependency beyond visibility" means.
        for folder in ["UI/", "Models/", "Meet/", "Dictation/"] {
            XCTAssertTrue(
                users.filter { $0.hasPrefix(folder) }.isEmpty,
                "\(folder) names \(Self.visibilityToken)")
        }
    }

    /// The pages of the Agents area are named by the two host files that mount
    /// them and by nothing else in the Workspace: no Workspace page can reach an
    /// Agents view, view model or helper.
    func testWorkspaceNamesTheAgentsFolderOnlyWhereItMountsIt() throws {
        let agentsRoot = Self.appSources.appending(path: "Agents", directoryHint: .isDirectory)
        var declared: Set<String> = []
        let agentsFiles = try swiftFiles(under: agentsRoot)
        XCTAssertGreaterThan(agentsFiles.count, 10, "the guard must not pass because it scanned nothing")
        for file in agentsFiles {
            declared.formUnion(Self.declaredTypes(in: try String(contentsOf: file, encoding: .utf8)))
        }
        XCTAssertTrue(declared.isSuperset(of: Self.mountTypes), "\(Self.mountTypes.subtracting(declared))")
        XCTAssertTrue(declared.contains("OverviewPage") && declared.contains("MemoryPage"))
        for file in try workspaceFiles() {
            let name = relativePath(file)
            let text = try String(contentsOf: file, encoding: .utf8)
            let allowed = Self.mountUsers.contains(name) ? Self.mountTypes : []
            let forbidden = declared.subtracting(allowed).sorted()
            XCTAssertEqual(Self.hits(of: forbidden, in: text), [], "\(name) names a type of the Agents folder")
        }
    }

    func testTheAgentsFolderHasNoDictationOrRecordingEntryPoint() throws {
        // The moved pages are the largest agent-facing code: they get the same scan, by name.
        let agentsRoot = Self.appSources.appending(path: "Agents", directoryHint: .isDirectory)
        for file in try swiftFiles(under: agentsRoot) {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(Self.hits(of: Self.humanOnlyTokens + Self.captureModules + Self.coreTokens, in: text), [],
                "\(relativePath(file))")
        }
    }

    // MARK: - One noun in the copy (A2.3 review M9)

    /// The user-facing area is "Agents". The retired noun "Agents CLI" is not
    /// used anywhere in the app, and a title (a page or state title, in Agents/
    /// or Shell/) names neither the binary nor the CLI. The binary `symbrain`
    /// appears in body copy only where the user must act (install command,
    /// path, version check).
    func testAgentsTitlesNameNeitherTheBinaryNorTheCLI() throws {
        for file in try swiftFiles(under: Self.appSources) {
            let text = try String(contentsOf: file, encoding: .utf8)
            let inAgentsSide = ["Agents", "Shell"].contains { file.path.contains("/Sources/SymDeskApp/\($0)/") }
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                let place = "\(relativePath(file)):\(index + 1)"
                XCTAssertFalse(code.contains("Agents CLI"), "\(place) uses the retired noun 'Agents CLI'")
                let isTitle = code.contains("title:") || code.contains(" Is Not ")
                    || code.contains("Not Responding") || code.contains("Not Usable")
                guard inAgentsSide, isTitle else { continue }
                // Only the quoted text is copy; identifiers on the same line (binarySearchDiagnostic) are not.
                let quoted = code.split(separator: "\"", omittingEmptySubsequences: false)
                    .enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
                for literal in quoted {
                    for noun in ["symbrain", "CLI", "binary"] {
                        XCTAssertFalse(literal.contains(noun), "\(place) names '\(noun)' in a title: \(literal)")
                    }
                }
            }
        }
    }

    // MARK: - The detectors themselves

    func testTheDetectorsSeeForbiddenUsesAndIgnoreComments() {
        let importing = "import SwiftUI\nimport SymDictationCore\nstruct A {}"
        XCTAssertEqual(Self.hits(of: Self.captureModules, in: importing), ["SymDictationCore"])
        let inserting = "func paste() { CGEventPost(.cghidEventTap, event) }"
        XCTAssertEqual(Self.hits(of: Self.humanOnlyTokens, in: inserting), ["CGEventPost"])
        let recording = "let host = RecordingHost.shared"
        XCTAssertEqual(Self.hits(of: Self.humanOnlyTokens, in: recording), ["RecordingHost"])
        let core = "let c = DeskCore.shared"
        XCTAssertEqual(Self.hits(of: Self.coreTokens, in: core), ["DeskCore"])
        let client = "let c = SymBrainClient()"
        XCTAssertEqual(Self.hits(of: Self.agentInternals, in: client), ["SymBrainClient"])
        let declared = Self.declaredTypes(in: "struct A: View {}\nprivate final class B {}\nenum C {}\n// struct D {}\n    enum Nested {}\nlet struct_ = 1\n@MainActor\nfinal class E {}\n@MainActor final class F {}")
        XCTAssertEqual(declared, ["A", "B", "C", "E", "F"])
        // Comments and longer identifiers are not hits.
        let prose = "// RecordingHost and DeskCore are mentioned here\nlet x = MyDeskCoreLike()"
        XCTAssertEqual(Self.hits(of: Self.humanOnlyTokens + Self.coreTokens, in: prose), [])
    }
}
