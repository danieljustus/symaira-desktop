import SymBrainCore
import SymairaCLIRunner
import SymairaTheme
import XCTest

@testable import SymDesk

/// The Agents write pages of the Desktop app (module plan A2.4): Harnesses and
/// Profiles against a stub `symbrain` script that records every argument list.
///
/// What these tests pin:
/// - the exact argv of install, uninstall, sync and profile remove,
/// - dry run is the default, and the key is `brain.syncDryRun`,
/// - a live sync, an install over an existing config and an uninstall cannot
///   run without their confirmation path,
/// - nothing writes and no sync runs when a page opens,
/// - `symbrain sync` is always given an explicit `--project` directory and the
///   app never passes on its own working directory (the CLI resolves its
///   targets against it, `brain/rust/symbrain-cli/src/sync_cli.rs:118,238`),
/// - loading, empty, error and unreachable for both pages.
///
/// Nothing here touches the user's home, real defaults or a real `symbrain`:
/// the stubs and the "home" are temporary folders and the defaults are
/// throw-away suites.
@MainActor
final class AgentsWritePagesTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        folders = []
        suites = []
        super.tearDown()
    }

    // MARK: - Stubs

    private func makeFolder(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "agents-write-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private func makeDefaults() -> UserDefaults {
        let name = "agents-write-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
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

    private static func harness(
        _ name: String, config: Bool = true, parsed: Bool = true, mcp: Bool = true, installed: Bool = false,
        profile: String? = nil
    ) -> String {
        let profileJSON = profile.map { "\"\($0)\"" } ?? "null"
        return """
            {"name":"\(name)","config_path":"/h/\(name).json","config_found":\(config),"config_parsed":\(parsed),\
            "supports_mcp_install":\(mcp),"installed":\(installed),"profile":\(profileJSON),\
            "profile_exists":true,"profile_missing":false}
            """
    }

    private static func doctor(_ harnesses: [String]) -> String {
        #"{"config_dir":{"path":"/c","exists":true},"data_dir":{"path":"/d","exists":true},"cache_dir":{"path":"/x","exists":true},"config":{"path":"/c/config.toml","exists":true,"parsed":true},"servers":[],"profiles":[],"harnesses":[\#(harnesses.joined(separator: ","))]}"#
    }

    private static let profileJSON =
        #"[{"name":"personal","description":"Everything","servers":[{"server":"memory","enabled":true,"mode":"read-write"}]}]"#

    private static let syncJSON =
        #"{"targets":[{"name":"claude","path":"/H/CLAUDE.md","status":"dry-run","message":"would update"}],"skills":[]}"#

    /// Answers the commands the two pages run; logs every call.
    private func makeBrain(harnesses: [String] = [], profiles: String = profileJSON, failAll: Bool = false) throws -> Stub {
        let folder = try makeFolder("symbrain")
        let log = folder.appending(path: "calls.log")
        let script = folder.appending(path: "symbrain")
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
            "doctor --json") echo '\(Self.doctor(harnesses))' ;;
            "profile list") echo '\(profiles)' ;;
            "sync --json") echo '\(Self.syncJSON)' ;;
            "install --harness") echo 'installed' ;;
            "uninstall --harness") echo 'uninstalled' ;;
            "profile remove") echo 'removed' ;;
            "profile add") echo 'added' ;;
            *) exit 64 ;;
            esac
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return Stub(binary: script, log: log)
    }

    private func client(_ stub: Stub?) -> SymBrainClient {
        SymBrainClient(userOverride: stub?.binary, searchPATH: "", extraDirectories: [], bundle: nil)
    }

    private func decodeHarness(_ json: String) throws -> HarnessStatus {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(HarnessStatus.self, from: Data(json.utf8))
    }

    // MARK: - Dry run: key and default

    func testTheDryRunKeyIsTheBrainKeyInTheDesktopDomain() {
        XCTAssertEqual(AgentsPreferenceKey.syncDryRun, "brain.syncDryRun")
    }

    func testDryRunIsOnByDefault() {
        let defaults = makeDefaults()
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults))
        defaults.set(false, forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertFalse(AgentsPreferenceKey.isSyncDryRun(in: defaults), "a deliberate live setting is kept")
        defaults.set(true, forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults))
        defaults.set("garbage", forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults), "anything but a stored false means dry run")
    }

    func testANewSyncModelStartsInDryRunAndRunsNothing() throws {
        let stub = try makeBrain()
        let vm = SyncViewModel(client: client(stub))
        XCTAssertTrue(vm.dryRun)
        XCTAssertTrue(vm.canSyncImmediately)
        XCTAssertEqual(stub.calls, [], "creating the model starts no process")
    }

    // MARK: - Sync argv and the project directory (never the app's cwd)

    func testADryRunSyncPassesTheExplicitProjectDirectory() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        await vm.sync()
        XCTAssertEqual(stub.calls, ["sync --json --dry-run --project \(home.path)"])
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "claude")
        XCTAssertNil(vm.errorMessage)
    }

    func testTheDefaultProjectDirectoryIsTheHomeFolderNotTheWorkingDirectory() throws {
        let stub = try makeBrain()
        let vm = SyncViewModel(client: client(stub))
        XCTAssertEqual(vm.projectDirectory, NSHomeDirectory())
        // A Finder-launched app starts in "/"; the process directory is never the answer.
        let elsewhere = try makeFolder("cwd")
        let saved = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(elsewhere.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(saved) }
        XCTAssertEqual(SyncViewModel(client: client(stub)).projectDirectory, NSHomeDirectory())
        XCTAssertNotEqual(vm.projectDirectory, FileManager.default.currentDirectoryPath)
    }

    func testTheWorkingDirectoryOfTheAppNeverReachesTheCLI() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let elsewhere = try makeFolder("cwd")
        let saved = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(elsewhere.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(saved) }
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        await vm.sync()
        let call = try XCTUnwrap(stub.calls.first)
        XCTAssertFalse(call.contains(elsewhere.path), call)
        XCTAssertTrue(call.hasSuffix("--project \(home.path)"), call)
    }

    func testNoAppSourceReadsItsOwnWorkingDirectory() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for relative in ["Sources/SymDeskApp/Agents", "brain/Sources/SymBrainCore/ViewModels.swift",
                         "brain/Sources/SymBrainCore/SymBrainClient.swift"] {
            let root = repo.appending(path: relative)
            var files = [root]
            if root.pathExtension != "swift" {
                files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
                    .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            }
            XCTAssertFalse(files.isEmpty, relative)
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                XCTAssertFalse(text.contains("currentDirectoryPath"), "\(file.lastPathComponent) reads the process cwd")
                XCTAssertFalse(text.contains("syncWorkingDirectory"), "\(file.lastPathComponent) shows the old cwd")
            }
        }
    }

    func testAnAbsoluteReportedPathIsShownAsIsAndARelativeOneUnderTheProjectDirectory() throws {
        let vm = SyncViewModel(client: client(nil), projectDirectory: "/Users/someone")
        let decoder = JSONDecoder()
        let absolute = try decoder.decode(
            SyncTargetStatus.self, from: Data(#"{"name":"a","path":"/x/CLAUDE.md","status":"ok"}"#.utf8))
        let relative = try decoder.decode(
            SyncTargetStatus.self, from: Data(#"{"name":"c","path":"./CLAUDE.md","status":"ok"}"#.utf8))
        XCTAssertEqual(vm.displayPath(for: absolute), "/x/CLAUDE.md")
        XCTAssertEqual(vm.displayPath(for: relative), "/Users/someone/CLAUDE.md")
    }

    // MARK: - Live sync needs its confirmation, every time

    func testALiveSyncCannotRunWithoutTheConfirmationPath() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        vm.dryRun = false
        XCTAssertFalse(vm.canSyncImmediately, "the page must show its alert first")
        await vm.sync()
        XCTAssertEqual(stub.calls, [], "refused: nothing started")
        XCTAssertNil(vm.syncSummary)
    }

    func testAConfirmedLiveSyncRunsOnceWithoutTheDryRunFlag() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        vm.dryRun = false
        vm.confirmLiveSync()
        await vm.sync()
        XCTAssertEqual(stub.calls, ["sync --json --project \(home.path)"])
        // The confirmation is used up: the next live sync asks again.
        XCTAssertFalse(vm.canSyncImmediately)
        await vm.sync()
        XCTAssertEqual(stub.calls.count, 1, "a second live sync without a new confirmation is refused")
    }

    func testLeavingDryRunNeverSyncsAndEnteringItPreviewsOnly() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        vm.dryRun = false
        await vm.dryRunChanged(to: false)
        XCTAssertEqual(stub.calls, [])
        vm.dryRun = true
        await vm.dryRunChanged(to: true)
        XCTAssertEqual(stub.calls, ["sync --json --dry-run --project \(home.path)"])
    }

    func testAConfirmationDoesNotCarryOverToADryRunToggleBackAndForth() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("home")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        vm.dryRun = false
        vm.confirmLiveSync()
        await vm.dryRunChanged(to: true)   // back to preview: the old confirmation is void
        vm.dryRun = false
        await vm.dryRunChanged(to: false)
        await vm.sync()
        XCTAssertEqual(stub.calls.filter { !$0.contains("--dry-run") }, [], "no live sync ran")
    }

    // MARK: - Opening the pages starts no write

    func testOpeningHarnessesOnlyReadsAndNeverSyncsOrInstalls() async throws {
        let stub = try makeBrain(harnesses: [Self.harness("claude", installed: true, profile: "personal")])
        let vm = HarnessesViewModel(client: client(stub))
        _ = SyncViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertEqual(Set(stub.calls), ["doctor --json", "profile list --json"])
        XCTAssertEqual(stub.calls.count, 2)
    }

    func testOpeningProfilesOnlyListsProfiles() async throws {
        let stub = try makeBrain()
        await ProfilesViewModel(client: client(stub)).loadProfiles()
        XCTAssertEqual(stub.calls, ["profile list --json"])
    }

    // MARK: - Exact argv

    func testInstallRunsInstallHarnessProfile() async throws {
        let stub = try makeBrain(harnesses: [Self.harness("claude")])
        let vm = HarnessesViewModel(client: client(stub))
        await vm.install(harness: "claude", profile: "personal", dryRun: false)
        XCTAssertEqual(stub.calls.first, "install --harness claude --profile personal")
        XCTAssertEqual(vm.operationResult, "installed")
        XCTAssertEqual(Set(stub.calls.dropFirst()), ["doctor --json", "profile list --json"], "then a refresh")
    }

    func testThePreviewInstallAndUninstallAddOnlyTheDryRunFlag() async throws {
        let stub = try makeBrain()
        _ = try await client(stub).install(harness: "cursor", profile: "restricted", dryRun: true)
        _ = try await client(stub).uninstall(harness: "cursor", dryRun: true)
        XCTAssertEqual(stub.calls, [
            "install --harness cursor --profile restricted --dry-run",
            "uninstall --harness cursor --dry-run",
        ])
    }

    func testUninstallRunsUninstallHarness() async throws {
        let stub = try makeBrain()
        let vm = HarnessesViewModel(client: client(stub))
        await vm.uninstall(harness: "claude", dryRun: false)
        XCTAssertEqual(stub.calls.first, "uninstall --harness claude")
        XCTAssertEqual(vm.operationResult, "uninstalled")
    }

    func testDeletingAProfileRunsProfileRemoveForce() async throws {
        let stub = try makeBrain()
        let vm = ProfilesViewModel(client: client(stub))
        let removed = await vm.removeProfile(name: "scratch")
        XCTAssertTrue(removed)
        XCTAssertEqual(stub.calls.first, "profile remove scratch --force")
    }

    func testCreatingAProfileRunsProfileAddFromTemplate() async throws {
        let stub = try makeBrain()
        _ = try await client(stub).profileAdd(name: "mine", from: "restricted")
        XCTAssertEqual(stub.calls, ["profile add mine --from restricted"])
    }

    // MARK: - Confirmation rules for install and uninstall

    func testInstallOverAnExistingConfigNeedsTheConfirmation() throws {
        let table: [(HarnessStatus, Bool, String)] = [
            (try decodeHarness(Self.harness("a", config: false)), false, "no config file yet: a new one is created"),
            (try decodeHarness(Self.harness("b", config: true, installed: false)), true, "an existing config is rewritten"),
            (try decodeHarness(Self.harness("c", config: true, installed: true, profile: "p")), true, "changing the profile"),
        ]
        for (harness, needs, why) in table {
            XCTAssertEqual(HarnessInstallPolicy.needsConfirmation(harness), needs, why)
        }
    }

    func testInstallAndUninstallConfirmationsNameTheirVerb() {
        XCTAssertEqual(HarnessInstallPolicy.installVerb, "Install Profile")
        XCTAssertEqual(HarnessInstallPolicy.uninstallVerb, "Uninstall")
        XCTAssertEqual(HarnessInstallPolicy.liveSyncVerb, "Run Live Sync")
        XCTAssertEqual(ProfileDeletePolicy.verb, "Delete Profile")
    }

    func testTheLiveSyncAlertNamesTheDirectoryItWritesInto() {
        let text = HarnessInstallPolicy.liveSyncMessage(projectDirectory: "/Users/someone")
        XCTAssertTrue(text.contains("/Users/someone"), text)
        XCTAssertFalse(text.contains("working directory"), text)
        XCTAssertTrue(text.contains("AGENTS.md"), "it names what it writes")
    }

    // MARK: - Harnesses: loading, empty, error, unreachable

    func testHarnessesAreLoadingUntilTheFirstLoadFinished() {
        XCTAssertEqual(PageLoad.state(hasLoaded: false, error: nil, value: [Int]()).probe, .loading)
    }

    func testHarnessesLoadedFromTheStub() async throws {
        let stub = try makeBrain(harnesses: [
            Self.harness("claude", installed: true, profile: "personal"),
            Self.harness("agents-md", config: false, mcp: false),
        ])
        let vm = HarnessesViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.harnesses.map(\.name), ["claude", "agents-md"])
        XCTAssertEqual(vm.harnesses.filter(\.supportsMcpInstall).map(\.name), ["claude"])
        XCTAssertEqual(vm.profiles.map(\.name), ["personal"])
        XCTAssertEqual(PageLoad.state(hasLoaded: true, error: vm.errorMessage, value: vm.harnesses).probe, .loaded)
    }

    func testNoHarnessDetectedIsTheEmptyList() async throws {
        let stub = try makeBrain(harnesses: [])
        let vm = HarnessesViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertNil(vm.errorMessage)
        XCTAssertTrue(vm.harnesses.filter(\.supportsMcpInstall).isEmpty)
    }

    func testAFailingCLIIsAHarnessesErrorNeverAnEmptyList() async throws {
        let vm = HarnessesViewModel(client: client(try makeBrain(failAll: true)))
        await vm.refresh()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.harnesses.isEmpty)
        XCTAssertEqual(
            PageLoad.state(hasLoaded: true, error: vm.errorMessage, value: vm.harnesses).probe,
            .failed(vm.errorMessage ?? ""))
    }

    func testAFailedInstallKeepsTheErrorAndWritesNoResult() async throws {
        let vm = HarnessesViewModel(client: client(try makeBrain(failAll: true)))
        await vm.install(harness: "claude", profile: "personal", dryRun: false)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.operationResult)
    }

    func testAFailingSyncIsAnInlineErrorWithItsCause() async throws {
        let vm = SyncViewModel(client: client(try makeBrain(failAll: true)), projectDirectory: NSTemporaryDirectory())
        await vm.sync()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.syncSummary)
        XCTAssertFalse(vm.isBinaryNotFound)
    }

    func testHarnessesWithoutTheCLIAreUnreachable() async {
        let vm = HarnessesViewModel(client: client(nil))
        await vm.refresh()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.harnesses.isEmpty)
        let sync = SyncViewModel(client: client(nil), projectDirectory: NSTemporaryDirectory())
        await sync.sync()
        XCTAssertTrue(sync.isBinaryNotFound)
        XCTAssertEqual(AgentsReachability.resolve(.missing, destination: .harnesses), .notInstalled)
        XCTAssertEqual(AgentsReachability.resolve(.failed("hung"), destination: .harnesses), .notResponding("hung"))
    }

    // MARK: - Profiles: loading, empty, error, unreachable

    func testProfilesLoadedEmptyAndLoading() async throws {
        XCTAssertEqual(PageLoad.state(hasLoaded: false, error: nil, value: [Int]()).probe, .loading)
        let vm = ProfilesViewModel(client: client(try makeBrain()))
        await vm.loadProfiles()
        XCTAssertEqual(vm.profiles.map(\.name), ["personal"])
        XCTAssertNil(vm.errorMessage)

        let empty = ProfilesViewModel(client: client(try makeBrain(profiles: "[]")))
        await empty.loadProfiles()
        XCTAssertTrue(empty.profiles.isEmpty)
        XCTAssertNil(empty.errorMessage, "an empty list is not an error")
    }

    func testAFailingCLIIsAProfilesErrorNeverNoProfiles() async throws {
        let vm = ProfilesViewModel(client: client(try makeBrain(failAll: true)))
        await vm.loadProfiles()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.profiles.isEmpty)
        XCTAssertEqual(
            PageLoad.state(hasLoaded: true, error: vm.errorMessage, value: vm.profiles).probe,
            .failed(vm.errorMessage ?? ""))
    }

    func testAFailedDeleteKeepsTheProfileAndShowsTheError() async throws {
        let vm = ProfilesViewModel(client: client(try makeBrain(failAll: true)))
        let removed = await vm.removeProfile(name: "scratch")
        XCTAssertFalse(removed)
        XCTAssertNotNil(vm.errorMessage)
    }

    func testProfilesWithoutTheCLIAreUnreachable() async {
        let vm = ProfilesViewModel(client: client(nil))
        await vm.loadProfiles()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.profiles.isEmpty)
        XCTAssertEqual(AgentsReachability.resolve(.missing, destination: .profiles), .notInstalled)
        XCTAssertEqual(AgentsReachability.resolve(.invalidOverride("No file."), destination: .profiles), .invalidPath("No file."))
    }

    // MARK: - Destinations

    func testTheAreaListsHarnessesAndProfilesAfterOverview() {
        XCTAssertEqual(
            AgentsDestination.allCases.map(\.rawValue),
            ["overview", "harnesses", "profiles", "memory", "skills", "activity"])
        XCTAssertEqual(
            AgentsDestination.commandEntries.map(\.label),
            ["Overview", "Harnesses", "Profiles", "Memory", "Skills", "Activity"])
        XCTAssertEqual(AgentsDestination.harnesses.icon, .terminal)
        XCTAssertEqual(AgentsDestination.profiles.icon, .shieldCheck)
        XCTAssertTrue(AgentsDestination.harnesses.needsCLI)
        XCTAssertTrue(AgentsDestination.profiles.needsCLI)
        XCTAssertEqual(AgentsDestination.resolved("harnesses"), .harnesses)
        XCTAssertEqual(AgentsDestination.resolved("credentials"), .overview, "Credentials is its own area (A4)")
    }
}
