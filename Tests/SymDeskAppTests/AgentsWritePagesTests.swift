import AppKit
import SwiftUI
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
/// - at the policy and view-model layer: a live sync refuses to run without
///   its confirmation, `HarnessInstallPolicy` decides which installs ask, and
///   the confirmation verbs are fixed,
/// - nothing writes and no sync runs when the page opens: through the view
///   model, and through the mounted `HarnessesPage` (its `.task` runs),
/// - `symbrain sync` is always given the explicit `--project` folder the user
///   chose (no home default, A2.4-fix I1) and never the app's own working
///   directory (the CLI resolves its targets against it,
///   `brain/rust/symbrain-cli/src/sync_cli.rs:118,238`),
/// - loading, empty, error and unreachable for both pages.
///
/// What they do not cover: the alerts, the toolbar and ⌘N are not driven. That
/// the page shows its alert before a live sync, and the install and uninstall
/// alerts, is source inspection plus the policy tests, not a click-through; a
/// running build is needed for that (see the A2.4-fix report).
///
/// Isolation (A2.4-fix I4): every test runs in an `IsolatedWorld`. The stub is
/// the only binary the client can run (no bundle, PATH or Homebrew search), the
/// child gets an isolated `HOME`/`CFFIXED_USER_HOME`, and preferences live in a
/// defaults domain named by a path inside the world, not in the real
/// `~/Library/Preferences`.
@MainActor
final class AgentsWritePagesTests: XCTestCase {
    private var world: IsolatedWorld!

    override func setUp() async throws {
        try await super.setUp()
        world = try IsolatedWorld()
    }

    override func tearDown() async throws {
        world.cleanUp()
        world = nil
        try await super.tearDown()
    }

    // MARK: - Stubs

    private func makeFolder(_ name: String) throws -> URL {
        try world.folder(name)
    }

    private func makeDefaults() -> UserDefaults {
        world.defaults()
    }

    private struct Stub {
        let binary: URL
        let log: URL
        let envLog: URL

        /// One line per call: the arguments.
        var calls: [String] {
            lines(log)
        }

        /// One line per call: `HOME|CFFIXED_USER_HOME|PWD` as the child saw them.
        var environments: [String] {
            lines(envLog)
        }

        private func lines(_ url: URL) -> [String] {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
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
        let envLog = folder.appending(path: "env.log")
        let script = folder.appending(path: "symbrain")
        let body =
            failAll
            ? """
            #!/bin/sh
            echo "$*" >> '\(log.path)'
            echo "$HOME|$CFFIXED_USER_HOME|$PWD" >> '\(envLog.path)'
            echo 'boom: the store is locked' >&2
            exit 1
            """
            : """
            #!/bin/sh
            echo "$*" >> '\(log.path)'
            echo "$HOME|$CFFIXED_USER_HOME|$PWD" >> '\(envLog.path)'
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
        return Stub(binary: script, log: log, envLog: envLog)
    }

    /// The isolated client: runs only the stub, in the isolated environment.
    private func client(_ stub: Stub?) -> SymBrainClient {
        world.client(stub: stub?.binary)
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

    /// The helper the page reads at start-up and the one the Brain app shares.
    /// Not the `@AppStorage` binding or a restart: this reads and writes a
    /// suite directly.
    func testTheDryRunHelperIsOnByDefaultAndKeepsAStoredLiveChoice() {
        let defaults = makeDefaults()
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults))
        defaults.set(false, forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertFalse(AgentsPreferenceKey.isSyncDryRun(in: defaults), "a deliberate live setting is kept")
        defaults.set(true, forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults))
        defaults.set("garbage", forKey: AgentsPreferenceKey.syncDryRun)
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults), "anything but a stored false means dry run")
    }

    func testTheSyncFolderKeyIsTheBrainKeyInTheDesktopDomain() {
        XCTAssertEqual(AgentsPreferenceKey.syncProjectDirectory, "brain.syncProjectDirectory")
        let defaults = makeDefaults()
        XCTAssertNil(AgentsPreferenceKey.storedSyncProjectDirectory(in: defaults), "no default folder")
        AgentsPreferenceKey.setSyncProjectDirectory("/some/folder", in: defaults)
        XCTAssertEqual(AgentsPreferenceKey.storedSyncProjectDirectory(in: defaults), "/some/folder")
        defaults.set("", forKey: AgentsPreferenceKey.syncProjectDirectory)
        XCTAssertNil(AgentsPreferenceKey.storedSyncProjectDirectory(in: defaults), "empty means none")
        AgentsPreferenceKey.setSyncProjectDirectory(nil, in: defaults)
        XCTAssertNil(defaults.object(forKey: AgentsPreferenceKey.syncProjectDirectory))
    }

    func testANewSyncModelStartsInDryRunAndRunsNothing() throws {
        let stub = try makeBrain()
        let vm = SyncViewModel(client: client(stub), projectDirectory: try makeFolder("project").path)
        XCTAssertTrue(vm.dryRun)
        XCTAssertTrue(vm.canSyncImmediately)
        XCTAssertEqual(stub.calls, [], "creating the model starts no process")
    }

    // MARK: - Sync argv and the project directory (never the app's cwd)

    func testADryRunSyncPassesTheExplicitProjectDirectory() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        await vm.sync()
        XCTAssertEqual(stub.calls, ["sync --json --dry-run --project \(home.path)"])
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "claude")
        XCTAssertNil(vm.errorMessage)
    }

    func testThereIsNoDefaultFolderAndNothingRunsWithoutOne() async throws {
        let stub = try makeBrain()
        let vm = SyncViewModel(client: client(stub))
        XCTAssertNil(vm.projectDirectory)
        XCTAssertNotEqual(vm.projectDirectory, NSHomeDirectory())
        XCTAssertEqual(vm.projectStatus, .notChosen)
        XCTAssertFalse(vm.canSync)
        await vm.sync()
        vm.dryRun = false
        vm.confirmLiveSync()
        await vm.sync()
        XCTAssertEqual(stub.calls, [], "neither a dry run nor a live sync starts without a chosen folder")
    }

    func testTheWorkingDirectoryOfTheAppNeverReachesTheCLI() async throws {
        let stub = try makeBrain()
        let home = try makeFolder("project")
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

    /// Structural only: it greps for two names. It cannot see what the CLI does
    /// with the working directory it inherits (see the known-gap test below).
    func testNoAppSourceNamesTheProcessWorkingDirectoryAPI() throws {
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

    /// Known gap, A2.4-fix I2: `CLIRunner` (CoreKit 0.23.0) has no working
    /// directory parameter, so the child inherits the app's. `--project` fixes
    /// the instruction files, not the skills half, which reads `.symskills.toml`
    /// from the working directory. This test pins the present behaviour so that
    /// the day CoreKit adds the parameter it has to be changed on purpose.
    func testKnownGapTheChildStillInheritsTheAppWorkingDirectory() async throws {
        let stub = try makeBrain()
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub), projectDirectory: project.path)
        await vm.sync()
        let childPWD = try XCTUnwrap(stub.environments.first?.split(separator: "|", omittingEmptySubsequences: false).last)
        XCTAssertEqual(
            URL(fileURLWithPath: String(childPWD)).resolvingSymlinksInPath().path,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path,
            "the child runs in the app's working directory, not in the project folder")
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
        let home = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub), projectDirectory: home.path)
        vm.dryRun = false
        XCTAssertFalse(vm.canSyncImmediately, "the page must show its alert first")
        await vm.sync()
        XCTAssertEqual(stub.calls, [], "refused: nothing started")
        XCTAssertNil(vm.syncSummary)
    }

    func testAConfirmedLiveSyncRunsOnceWithoutTheDryRunFlag() async throws {
        // The stub is the only binary this client can run: a live sync here
        // can never reach a real `symbrain`.
        XCTAssertEqual(client(try makeBrain()).resolveBinary()?.lastPathComponent, "symbrain")
        let stub = try makeBrain()
        let home = try makeFolder("project")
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
        let home = try makeFolder("project")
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
        let home = try makeFolder("project")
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

    /// Model level: refreshing reads, and creating the sync model starts nothing.
    func testRefreshingTheHarnessesModelOnlyReadsAndNeverSyncsOrInstalls() async throws {
        let stub = try makeBrain(harnesses: [Self.harness("claude", installed: true, profile: "personal")])
        let vm = HarnessesViewModel(client: client(stub))
        _ = SyncViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertEqual(Set(stub.calls), ["doctor --json", "profile list --json"])
        XCTAssertEqual(stub.calls.count, 2)
    }

    func testLoadingTheProfilesModelOnlyListsProfiles() async throws {
        let stub = try makeBrain()
        await ProfilesViewModel(client: client(stub)).loadProfiles()
        XCTAssertEqual(stub.calls, ["profile list --json"])
    }

    /// Page level: the real `HarnessesPage` is mounted in a window, so its
    /// `.task` runs. Even with Dry Run off, a chosen folder and a stored
    /// "live" choice, opening only reads: no sync, no install, no uninstall.
    func testMountingTheHarnessesPageRunsOnlyReadCommands() async throws {
        let stub = try makeBrain(harnesses: [Self.harness("claude", installed: true, profile: "personal")])
        let defaults = makeDefaults()
        defaults.set(false, forKey: AgentsPreferenceKey.syncDryRun)
        defaults.set(try makeFolder("project").path, forKey: AgentsPreferenceKey.syncProjectDirectory)
        let host = NSHostingView(rootView: HarnessesPage(client: client(stub), defaults: defaults))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<200 where Set(stub.calls) != ["doctor --json", "profile list --json"] {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        // Give a (wrongly) started sync time to show up.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Set(stub.calls), ["doctor --json", "profile list --json"], "opening the page only reads")
        withExtendedLifetime(window) {}
    }

    func testMountingTheProfilesPageOnlyListsProfiles() async throws {
        let stub = try makeBrain()
        let host = NSHostingView(rootView: ProfilesPage(client: client(stub)))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<200 where stub.calls.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(stub.calls, ["profile list --json"])
        withExtendedLifetime(window) {}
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

    /// The policy only: it says which installs ask. That the page shows the
    /// alert is source inspection (`HarnessRows.install`), not exercised here.
    func testThePolicyAsksBeforeAnInstallOverAnExistingConfig() throws {
        let table: [(HarnessStatus, Bool, String)] = [
            (try decodeHarness(Self.harness("a", config: false)), false, "no config file yet: a new one is created"),
            (try decodeHarness(Self.harness("b", config: true, installed: false)), true, "an existing config is rewritten"),
            (try decodeHarness(Self.harness("c", config: true, installed: true, profile: "p")), true, "changing the profile"),
        ]
        for (harness, needs, why) in table {
            XCTAssertEqual(HarnessInstallPolicy.needsConfirmation(harness), needs, why)
        }
    }

    func testTheConfirmationVerbsAreFixed() {
        XCTAssertEqual(HarnessInstallPolicy.installVerb, "Install Profile")
        XCTAssertEqual(HarnessInstallPolicy.uninstallVerb, "Uninstall")
        XCTAssertEqual(HarnessInstallPolicy.liveSyncVerb, "Run Live Sync")
        XCTAssertEqual(ProfileDeletePolicy.verb, "Delete Profile")
    }

    func testTheLiveSyncAlertTextNamesTheDirectoryItWritesInto() {
        let text = HarnessInstallPolicy.liveSyncMessage(projectDirectory: "/Users/someone")
        XCTAssertTrue(text.contains("/Users/someone"), text)
        XCTAssertFalse(text.contains("home"), text)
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
        XCTAssertTrue(vm.harnesses.isEmpty)
    }

    /// Only instruction-only harnesses is not "no harness detected": the page
    /// keys its empty state on the whole list (A2.4-fix M2). The decision is the
    /// list being empty; the model gives that list.
    func testOnlyInstructionOnlyHarnessesIsAListThatIsNotEmpty() async throws {
        let stub = try makeBrain(harnesses: [Self.harness("agents-md", config: false, mcp: false)])
        let vm = HarnessesViewModel(client: client(stub))
        await vm.refresh()
        XCTAssertNil(vm.errorMessage)
        XCTAssertFalse(vm.harnesses.isEmpty)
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
        let vm = SyncViewModel(client: client(try makeBrain(failAll: true)), projectDirectory: try makeFolder("project").path)
        await vm.sync()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.syncSummary)
        XCTAssertFalse(vm.isBinaryNotFound)
    }

    func testHarnessesWithoutTheCLIAreUnreachable() async throws {
        let vm = HarnessesViewModel(client: client(nil))
        await vm.refresh()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.harnesses.isEmpty)
        let sync = SyncViewModel(client: client(nil), projectDirectory: try makeFolder("project").path)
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
