import SymBrainCore
import SymairaCLIRunner
import SymairaTheme
import XCTest

@testable import SymDesk

/// The Agents pages of the Desktop app (module plan A2.3) against a stub
/// `symbrain` script: loading, empty, error and unreachable for each page,
/// and the rule that the module probes (Operate doctor, Scope scan) run only
/// from their buttons. A page is its view model plus a thin mapping to the
/// shared page states (`PageLoad`, `AgentsReachability`), so the tests drive the
/// real view models and the real mappings; the rendered tree is a
/// running-build check.
///
/// Nothing here touches the user's home: the audit log lives in a temporary
/// `SYMBRAIN_DATA_HOME`, the stubs are temporary scripts and every call is
/// recorded so a test can say which processes ran.
@MainActor
final class AgentsPagesTests: XCTestCase {
    private var folders: [URL] = []
    private var savedDataHome: String?

    override func setUp() {
        super.setUp()
        savedDataHome = ProcessInfo.processInfo.environment["SYMBRAIN_DATA_HOME"]
    }

    override func tearDown() {
        if let savedDataHome { setenv("SYMBRAIN_DATA_HOME", savedDataHome, 1) } else { unsetenv("SYMBRAIN_DATA_HOME") }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    // MARK: - Stubs

    private func makeFolder(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "agents-pages-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private struct Stub {
        let binary: URL
        let log: URL

        /// One line per call: the arguments.
        var calls: [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
    }

    private static let doctorJSON =
        #"{"config_dir":{"path":"/c","exists":true},"data_dir":{"path":"/d","exists":true},"cache_dir":{"path":"/x","exists":true},"config":{"path":"/c/config.toml","exists":true,"parsed":true},"servers":[],"profiles":[],"harnesses":[]}"#

    /// A script that logs its arguments and answers from `cases` (a shell
    /// `case` body keyed on "$1 $2"). Unknown commands exit 64.
    private func makeScript(_ tool: String, cases: String, failAll: Bool = false) throws -> Stub {
        let folder = try makeFolder(tool)
        let log = folder.appending(path: "calls.log")
        let script = folder.appending(path: tool)
        let body =
            failAll
            ? """
            #!/bin/sh
            echo "$*" >> '\(log.path)'
            echo 'boom: the store is locked' >&2
            exit 1
            """
            : """
            #!/bin/sh
            echo "$*" >> '\(log.path)'
            case "$1 $2" in
            \(cases)
            *) exit 64 ;;
            esac
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return Stub(binary: script, log: log)
    }

    private func client(_ stub: Stub?) -> SymBrainClient {
        SymBrainClient(
            userOverride: stub?.binary, searchPATH: "", extraDirectories: [], bundle: nil)
    }

    private func healthyBrain(memory: String = "[]", skills: String = #"{"skills":[]}"#) throws -> Stub {
        try makeScript(
            "symbrain",
            cases: """
                "version --json") echo '{"tool":"symbrain","version":"9.9.9","schema_version":1}' ;;
                "doctor --json") echo '\(Self.doctorJSON)' ;;
                "profile list") echo '[]' ;;
                "memory list") echo '\(memory)' ;;
                "memory rules") echo '[]' ;;
                "memory query-log") echo '{}' ;;
                "skills list") echo '\(skills)' ;;
                "skills status") echo '{}' ;;
                "skills targets") echo '{}' ;;
                "skills log") echo '{}' ;;
                "config get") echo 'false' ;;
                """)
    }

    private func failingBrain() throws -> Stub { try makeScript("symbrain", cases: "", failAll: true) }

    private func useAuditHome(_ lines: [String] = []) throws {
        let home = try makeFolder("audit-home")
        let audit = home.appending(path: "audit", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: audit, withIntermediateDirectories: true)
        if !lines.isEmpty {
            try lines.joined(separator: "\n").write(
                to: audit.appending(path: "default.jsonl"), atomically: true, encoding: .utf8)
        }
        setenv("SYMBRAIN_DATA_HOME", home.path, 1)
    }

    // MARK: - Shared state mapping

    func testALoadingListIsNotAnEmptyOne() {
        XCTAssertEqual(PageLoad.listPhase(isLoading: true, error: nil, detail: nil, isEmpty: true), .loading)
        XCTAssertEqual(PageLoad.listPhase(isLoading: false, error: nil, detail: nil, isEmpty: true), .empty)
        XCTAssertEqual(PageLoad.listPhase(isLoading: false, error: nil, detail: nil, isEmpty: false), .content)
    }

    func testAFailedLoadIsAnErrorNeverAnEmptyList() {
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: false, error: "No access.", detail: "Check it.", isEmpty: true),
            .failed("No access.\nCheck it."))
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: false, error: "No access.", detail: nil, isEmpty: true), .failed("No access."))
        // Rows already shown stay; the error is a notice above them.
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: false, error: "No access.", detail: nil, isEmpty: false), .content)
    }

    func testThePageStateIsLoadingUntilTheFirstLoadFinished() {
        let loading: SymairaPageLoadStateProbe = PageLoad.state(hasLoaded: false, error: nil, value: [Int]()).probe
        XCTAssertEqual(loading, .loading)
        XCTAssertEqual(PageLoad.state(hasLoaded: true, error: nil, value: [1]).probe, .loaded)
        XCTAssertEqual(PageLoad.state(hasLoaded: true, error: "boom", value: [Int]()).probe, .failed("boom"))
        XCTAssertEqual(PageLoad.state(hasLoaded: false, error: "boom", value: [Int]()).probe, .failed("boom"))
    }

    // MARK: - Overview

    func testOverviewLoadsTheDoctorReportFromTheStub() async throws {
        let stub = try healthyBrain()
        let vm = DashboardViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertNil(vm.errorMessage)
        XCTAssertFalse(vm.isBinaryNotFound)
        XCTAssertEqual(vm.versionInfo?.version, "9.9.9")
        XCTAssertEqual(vm.doctorReport?.config.exists, true)
        XCTAssertEqual(Set(stub.calls), ["version --json", "doctor --json"], "reads only")
    }

    func testOverviewReportsAFailingCLIAsAnErrorWithItsCause() async throws {
        let vm = DashboardViewModel(client: client(try failingBrain()))
        await vm.refresh()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertFalse(vm.isBinaryNotFound)
        XCTAssertNil(vm.doctorReport, "no zeros after a failed load (STATE-8)")
        XCTAssertEqual(PageLoad.state(hasLoaded: true, error: vm.errorMessage, value: vm.doctorReport).probe,
            .failed(vm.errorMessage ?? ""))
    }

    func testOverviewWithoutTheCLIIsUnreachable() async {
        let vm = DashboardViewModel(client: client(nil))
        await vm.refresh()
        XCTAssertTrue(vm.isBinaryNotFound)
        XCTAssertNil(vm.doctorReport)
        XCTAssertFalse(client(nil).binarySearchDiagnostic.isEmpty, "the page lists where it looked")
    }

    // MARK: - Memory

    private static let memoryRow =
        #"[{"id":"m1","content":"Prefers tabs","scope":"global","created_at":"2026-11-01T10:00:00Z"}]"#

    func testMemoryShowsRowsEmptyAndLoadingStates() async throws {
        try useAuditHome()
        let full = MemoryViewModel(client: MemoryClient(brain: client(try healthyBrain(memory: Self.memoryRow))))
        XCTAssertEqual(full.availability, .checking, "before the first load the page says so")
        await full.refresh()
        XCTAssertEqual(full.availability, .ready)
        XCTAssertEqual(full.memories.count, 1)
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: full.isLoading, error: full.errorMessage, detail: full.errorDetail,
                isEmpty: full.memories.isEmpty), .content)

        let empty = MemoryViewModel(client: MemoryClient(brain: client(try healthyBrain(memory: "[]"))))
        await empty.refresh()
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: empty.isLoading, error: empty.errorMessage, detail: empty.errorDetail,
                isEmpty: empty.memories.isEmpty), .empty)
    }

    func testMemoryShowsAStoreErrorInTheListsPlace() async throws {
        try useAuditHome()
        let vm = MemoryViewModel(client: MemoryClient(brain: client(try failingBrain())))
        await vm.refresh()
        XCTAssertEqual(vm.availability, .ready, "the binary is there; the store failed")
        XCTAssertNotNil(vm.errorMessage)
        guard case .failed(let message) = PageLoad.listPhase(
            isLoading: vm.isLoading, error: vm.errorMessage, detail: vm.errorDetail, isEmpty: vm.memories.isEmpty)
        else { return XCTFail("a failed load must not read as an empty store") }
        XCTAssertFalse(message.isEmpty)
    }

    func testMemoryWithoutTheCLIIsUnreachable() async throws {
        try useAuditHome()
        let vm = MemoryViewModel(client: MemoryClient(brain: client(nil)))
        await vm.refresh()
        XCTAssertEqual(vm.availability, .missing)
        XCTAssertTrue(vm.isBinaryNotFound)
    }

    // MARK: - Skills

    func testSkillsShowRowsEmptyAndErrorStates() async throws {
        try useAuditHome()
        let withSkills = SkillsViewModel(
            client: SkillsClient(brain: client(try healthyBrain(skills: #"{"skills":[{"name":"deploy","path":"/s/deploy"}]}"#))))
        await withSkills.refresh()
        XCTAssertEqual(withSkills.skills.map(\.name), ["deploy"])

        let empty = SkillsViewModel(client: SkillsClient(brain: client(try healthyBrain())))
        await empty.refresh()
        XCTAssertEqual(
            PageLoad.listPhase(isLoading: empty.isLoading, error: empty.errorMessage, detail: empty.errorDetail,
                isEmpty: empty.skills.isEmpty), .empty)

        let failing = SkillsViewModel(client: SkillsClient(brain: client(try failingBrain())))
        await failing.refresh()
        guard case .failed = PageLoad.listPhase(
            isLoading: failing.isLoading, error: failing.errorMessage, detail: failing.errorDetail,
            isEmpty: failing.skills.isEmpty)
        else { return XCTFail("a failed load must not read as an empty library") }
    }

    func testSkillsWithoutTheCLIAreUnreachable() async throws {
        let vm = SkillsViewModel(client: SkillsClient(brain: client(nil)))
        await vm.refresh()
        XCTAssertEqual(vm.availability, .missing)
    }

    // MARK: - Activity

    func testActivityReadsTheAuditLogWithoutTheCLI() async throws {
        let line =
            #"{"timestamp":"2026-11-01T10:00:00.000Z","profile":"default","server":"memory","tool":"memory_get","duration_ms":12,"status":"ok"}"#
        try useAuditHome([line])
        let vm = AuditViewModel(client: client(nil))
        await vm.refresh()
        XCTAssertEqual(vm.entries.count, 1)
        XCTAssertEqual(vm.entries.first?.tool, "memory_get")
        XCTAssertFalse(AgentsDestination.activity.needsCLI)
    }

    func testActivityEmptyLogIsTheEmptyState() async throws {
        try useAuditHome()
        let vm = AuditViewModel(client: client(nil))
        XCTAssertEqual(PageLoad.state(hasLoaded: false, error: nil, value: vm.entries).probe, .loading)
        await vm.refresh()
        XCTAssertTrue(vm.entries.isEmpty)
        XCTAssertEqual(PageLoad.state(hasLoaded: true, error: nil, value: vm.entries).probe, .loaded)
    }

    func testActivityProfileFilterFailureIsNotFatal() async throws {
        try useAuditHome()
        let vm = AuditViewModel(client: client(try failingBrain()))
        await vm.loadProfiles()
        await vm.refresh()
        XCTAssertTrue(vm.profiles.isEmpty)
        XCTAssertTrue(vm.entries.isEmpty)
    }

    // MARK: - Unreachable, at the area

    func testReachabilityFollowsTheStatusLine() {
        let table: [(AppStatus.State, AgentsDestination, AgentsReachability)] = [
            (.checking, .overview, .reachable),
            (.ready(version: "1"), .memory, .reachable),
            (.missing, .overview, .notInstalled),
            (.missing, .memory, .notInstalled),
            (.missing, .skills, .notInstalled),
            (.failed("hung"), .skills, .notResponding("hung")),
            (.invalidOverride("No file."), .overview, .invalidPath("No file.")),
            // Activity reads the local log and works whatever the CLI does.
            (.missing, .activity, .reachable),
            (.failed("hung"), .activity, .reachable),
            (.invalidOverride("No file."), .activity, .reachable),
        ]
        for (state, destination, expected) in table {
            XCTAssertEqual(AgentsReachability.resolve(state, destination: destination), expected, "\(state) \(destination)")
        }
    }

    // MARK: - Destinations

    func testTheAreaListsOnlyPagesThatExist() {
        // Harnesses and Profiles arrived with A2.4; their own tests are in AgentsWritePagesTests.
        XCTAssertEqual(
            AgentsDestination.allCases.map(\.rawValue),
            ["overview", "harnesses", "profiles", "memory", "skills", "activity"])
        XCTAssertEqual(
            AgentsDestination.commandEntries.map(\.label),
            ["Overview", "Harnesses", "Profiles", "Memory", "Skills", "Activity"])
        XCTAssertNil(AgentsDestination(rawValue: "credentials"), "no dead link to credentials before A4")
        XCTAssertEqual(AgentsDestination.resolved(nil), .overview)
        XCTAssertEqual(AgentsDestination.resolved("credentials"), .overview, "a stored unknown page opens Overview")
        XCTAssertEqual(AgentsDestination.resolved("skills"), .skills)
        XCTAssertEqual(AgentsDestination.storageKey, "desk.destination.agents")
        XCTAssertEqual(AgentsDestination.allCases.filter(\.showsTopography), [.overview])
    }

    func testNoMovedPageLinksToAPageThatDoesNotExistYet() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/SymDeskApp/Agents", directoryHint: .isDirectory)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for phrase in ["Credentials page", "Destination = ."] {
                XCTAssertFalse(text.contains(phrase), "\(file.lastPathComponent) mentions \(phrase)")
            }
        }
    }

    func testTheMovedHelpersDoNotClashWithDesktopNames() {
        // Both exist in the app module: the Desktop document viewer's and Brain's badge flow.
        XCTAssertNotEqual(String(describing: FlowLayout.self), String(describing: BadgeFlowLayout.self))
    }

    // MARK: - Module sheets: probes only from their buttons

    private func moduleTool(_ tool: String) throws -> Stub {
        try makeScript(tool, cases: """
            "doctor ") echo 'not json' ;;
            "version ") echo 'not json' ;;
            "scan ") echo 'not json' ;;
            "doctor") echo 'not json' ;;
            "version") echo 'not json' ;;
            "scan") echo 'not json' ;;
            """)
    }

    private func brainWithModule(_ module: String, enabled: Bool) throws -> Stub {
        try makeScript(
            "symbrain",
            cases: """
                "config get") echo '\(enabled)' ;;
                "doctor --json") echo '\(Self.doctorJSON)' ;;
                "profile list") echo '[]' ;;
                """)
    }

    func testOperateDoctorAndVersionCheckRunOnlyFromTheirButtons() async throws {
        try useAuditHome()
        let brain = try brainWithModule("operate", enabled: true)
        let operate = try moduleTool("symoperate")
        let vm = OperateViewModel(
            symbrainClient: client(brain),
            client: OperateClient(userOverride: operate.binary, searchPATH: "", extraDirectories: []))
        await vm.refresh()  // what opening the sheet does
        XCTAssertTrue(operate.calls.isEmpty, "opening the sheet starts no symoperate process: \(operate.calls)")
        XCTAssertTrue(vm.moduleEnabled)

        await vm.runDoctor()  // the button
        XCTAssertEqual(operate.calls.count, 1)
        XCTAssertTrue(operate.calls[0].hasPrefix("doctor"))
        await vm.checkVersion()  // the other button
        XCTAssertEqual(operate.calls.count, 2)
        XCTAssertTrue(operate.calls[1].hasPrefix("version"))
    }

    func testScanRunsOnlyFromItsButton() async throws {
        try useAuditHome()
        let brain = try brainWithModule("scope", enabled: true)
        let scope = try moduleTool("symscope")
        let vm = ScopeViewModel(
            symbrainClient: client(brain),
            client: ScopeClient(userOverride: scope.binary, searchPATH: "", extraDirectories: []))
        await vm.refresh()
        XCTAssertTrue(scope.calls.isEmpty, "opening the sheet runs no scan and no version call: \(scope.calls)")
        await vm.runScan()
        XCTAssertEqual(scope.calls.count, 1)
        XCTAssertTrue(scope.calls[0].hasPrefix("scan"))
    }

    func testADisabledModuleStartsNoProbeAtAll() async throws {
        try useAuditHome()
        let brain = try brainWithModule("scope", enabled: false)
        let scope = try moduleTool("symscope")
        let vm = ScopeViewModel(
            symbrainClient: client(brain),
            client: ScopeClient(userOverride: scope.binary, searchPATH: "", extraDirectories: []))
        await vm.refresh()
        XCTAssertFalse(vm.moduleEnabled)
        XCTAssertTrue(scope.calls.isEmpty, "no symscope process while the module is off")
        XCTAssertEqual(brain.calls, ["config get modules.scope"], "only the switch is read: no doctor, no profile list")
        XCTAssertNil(vm.binaryPath)
        XCTAssertTrue(vm.profileExposure.isEmpty)

        let operate = try moduleTool("symoperate")
        let operateBrain = try brainWithModule("operate", enabled: false)
        let operateVM = OperateViewModel(
            symbrainClient: client(operateBrain),
            client: OperateClient(userOverride: operate.binary, searchPATH: "", extraDirectories: []))
        await operateVM.refresh()
        XCTAssertTrue(operate.calls.isEmpty)
        XCTAssertEqual(operateBrain.calls, ["config get modules.operate"])
    }

    func testTheModuleClientsSearchTheHomeInstallFolder() throws {
        // `~/.symaira/bin` is expanded, as for `symbrain` (A2.2); a literal `~` would be
        // a folder under the working directory.
        let home = try makeFolder("home")
        let bin = home.appending(path: ".symaira/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appending(path: "symscope")
        try "#!/bin/sh\nexit 0\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let withHome = ScopeClient(searchPATH: "", extraDirectories: [bin.path])
        XCTAssertEqual(withHome.resolveBinary()?.path, tool.path)
        let literal = ScopeClient(searchPATH: "", extraDirectories: ["~/.symaira/bin", "relative/bin"])
        XCTAssertTrue(
            literal.locator.extraDirectories.allSatisfy { $0.hasPrefix("/") },
            "a relative folder is never searched: \(literal.locator.extraDirectories)")
    }
}

// MARK: - Helpers

/// A comparable view of `SymairaPageLoadState`, whose values are not Equatable.
enum SymairaPageLoadStateProbe: Equatable {
    case idle, loading, loaded
    case failed(String)
}

extension SymairaPageLoadState {
    var probe: SymairaPageLoadStateProbe {
        switch self {
        case .idle: .idle
        case .loading: .loading
        case .loaded: .loaded
        case .failed(let message): .failed(message)
        }
    }
}
