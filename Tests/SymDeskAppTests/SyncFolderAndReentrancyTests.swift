import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// A2.4-fix I1 and I3 against a stub `symbrain` that records its calls and can
/// be slow: no folder means no sync, and overlapping syncs never corrupt state.
@MainActor
final class SyncFolderAndReentrancyTests: XCTestCase {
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

    private func makeFolder(_ name: String) throws -> URL {
        try world.folder(name)
    }

    /// Call n of `sync --json` sleeps `delays[n-1]` seconds and reports a
    /// single target named `target<n>`. The call is logged only after its
    /// number is taken, so a test that waits for log line n knows call n+1
    /// gets the next number (otherwise two calls racing under load could
    /// swap numbers and delays).
    private func makeSlowStub(delays: [Int]) throws -> (binary: URL, log: URL) {
        let folder = try makeFolder("stub")
        let log = folder.appending(path: "calls.log")
        let counter = folder.appending(path: "counter")
        let script = folder.appending(path: "symbrain")
        let cases = delays.enumerated().map { "\($0.offset + 1)) sleep \($0.element) ;;" }.joined(separator: "\n")
        let body = """
            #!/bin/sh
            n=$(( $(cat '\(counter.path)' 2>/dev/null || echo 0) + 1 ))
            echo $n > '\(counter.path)'
            echo "$*" >> '\(log.path)'
            case $n in
            \(cases)
            esac
            echo "{\\"targets\\":[{\\"name\\":\\"target$n\\",\\"path\\":\\"/H/CLAUDE.md\\",\\"status\\":\\"ok\\"}],\\"skills\\":[]}"
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, log)
    }

    private func calls(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func client(_ binary: URL) -> SymBrainClient {
        world.client(stub: binary)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - I1: no folder, no sync

    func testSyncWithoutAChosenFolderStartsNothing() async throws {
        let stub = try makeSlowStub(delays: [0])
        let vm = SyncViewModel(client: client(stub.binary))
        XCTAssertNotEqual(vm.projectDirectory, NSHomeDirectory(), "the home folder is never a default")
        await vm.sync()
        XCTAssertEqual(calls(stub.log), [], "no folder chosen: no process")
        XCTAssertNil(vm.syncSummary)
    }

    func testSyncWithAMissingFolderStartsNothing() async throws {
        let stub = try makeSlowStub(delays: [0])
        let gone = try makeFolder("gone")
        try FileManager.default.removeItem(at: gone)
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: gone.path)
        await vm.sync()
        XCTAssertEqual(calls(stub.log), [], "the folder is checked on every use")
        XCTAssertNil(vm.syncSummary)
    }

    // MARK: - I3: serialized, newest wins

    func testAnOlderPreviewNeverOverwritesANewerOne() async throws {
        let stub = try makeSlowStub(delays: [2, 0])
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: project.path)
        let first = Task { await vm.sync() }
        try await waitUntil("the first call") { self.calls(stub.log).count == 1 }
        await vm.sync()
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "target2")
        await first.value
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "target2", "a stale completion must not win")
        XCTAssertFalse(vm.isLoading)
    }

    func testAStaleCompletionDoesNotClearLoadingOfTheNewerRun() async throws {
        let stub = try makeSlowStub(delays: [1, 3])
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: project.path)
        let first = Task { await vm.sync() }
        try await waitUntil("the first call") { self.calls(stub.log).count == 1 }
        let second = Task { await vm.sync() }
        try await waitUntil("the second call") { self.calls(stub.log).count == 2 }
        await first.value
        XCTAssertTrue(vm.isLoading, "the newer run is still going")
        await second.value
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "target2")
    }

    func testAPreviewNeverOverlapsARunningLiveSync() async throws {
        let stub = try makeSlowStub(delays: [2, 0])
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: project.path)
        vm.dryRun = false
        vm.confirmLiveSync()
        let live = Task { await vm.sync() }
        try await waitUntil("the live call") { self.calls(stub.log).count == 1 }
        vm.dryRun = true
        await vm.dryRunChanged(to: true)
        XCTAssertEqual(calls(stub.log).count, 1, "no second process while the live sync writes")
        XCTAssertTrue(vm.isLoading)
        await live.value
        XCTAssertEqual(calls(stub.log).count, 1)
        XCTAssertEqual(vm.syncSummary?.targets.first?.name, "target1")
        XCTAssertFalse(vm.isLoading)
    }

    // MARK: - I1: the folder is bound to the confirmation and to the page state

    func testAFolderChangeDuringAPreviewDropsItsResult() async throws {
        let stub = try makeSlowStub(delays: [2])
        let first = try makeFolder("first")
        let second = try makeFolder("second")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: first.path)
        let preview = Task { await vm.sync() }
        try await waitUntil("the preview call") { self.calls(stub.log).count == 1 }
        XCTAssertTrue(vm.selectProject(second.path))
        XCTAssertFalse(vm.isLoading)
        await preview.value
        XCTAssertNil(vm.syncSummary, "the result belongs to the old folder")
        XCTAssertEqual(vm.projectDirectory, second.path)
    }

    func testTheFolderCannotChangeWhileALiveSyncWrites() async throws {
        let stub = try makeSlowStub(delays: [2])
        let first = try makeFolder("first")
        let second = try makeFolder("second")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: first.path)
        vm.dryRun = false
        vm.confirmLiveSync()
        let live = Task { await vm.sync() }
        try await waitUntil("the live call") { self.calls(stub.log).count == 1 }
        XCTAssertFalse(vm.selectProject(second.path))
        XCTAssertEqual(vm.projectDirectory, first.path)
        await live.value
        XCTAssertEqual(vm.summaryProjectDirectory, first.path)
        XCTAssertFalse(vm.summaryWasDryRun)
    }

    func testAResultIsLabelledWithTheModeAndFolderThatProducedIt() async throws {
        let stub = try makeSlowStub(delays: [0])
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: project.path)
        await vm.sync()
        XCTAssertTrue(vm.summaryWasDryRun)
        vm.dryRun = false   // the switch moved on; the shown preview is still a preview
        XCTAssertTrue(vm.summaryWasDryRun)
        XCTAssertEqual(vm.summaryProjectDirectory, project.path)
    }

    func testLeavingDryRunCancelsARunningPreviewAndIgnoresItsResult() async throws {
        let stub = try makeSlowStub(delays: [2])
        let project = try makeFolder("project")
        let vm = SyncViewModel(client: client(stub.binary), projectDirectory: project.path)
        let preview = Task { await vm.sync() }
        try await waitUntil("the preview call") { self.calls(stub.log).count == 1 }
        vm.dryRun = false
        await vm.dryRunChanged(to: false)
        XCTAssertFalse(vm.isLoading)
        await preview.value
        XCTAssertNil(vm.syncSummary, "a preview that finishes after the switch left dry run is not shown")
        XCTAssertEqual(calls(stub.log).count, 1, "leaving dry run never starts a sync")
    }
}

/// A2.4-fix I4: what a test is allowed to reach.
@MainActor
final class TestIsolationTests: XCTestCase {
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

    private func makeEnvStub() throws -> (URL, URL) {
        let folder = try world.folder("stub")
        let log = folder.appending(path: "env.log")
        let script = folder.appending(path: "symbrain")
        let body = """
            #!/bin/sh
            echo "HOME=$HOME" >> '\(log.path)'
            echo "CFFIXED=$CFFIXED_USER_HOME" >> '\(log.path)'
            echo "XDG_CONFIG_HOME=$XDG_CONFIG_HOME" >> '\(log.path)'
            echo "XDG_DATA_HOME=$XDG_DATA_HOME" >> '\(log.path)'
            echo '{"targets":[],"skills":[]}'
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, log)
    }

    func testTheChildSeesAnIsolatedHomeAndXDGFolders() async throws {
        let (script, log) = try makeEnvStub()
        let project = try world.folder("project")
        let vm = SyncViewModel(client: world.client(stub: script), projectDirectory: project.path)
        await vm.sync()
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [
            "HOME=\(world.home.path)",
            "CFFIXED=\(world.home.path)",
            "XDG_CONFIG_HOME=\(world.home.path)/.config",
            "XDG_DATA_HOME=\(world.home.path)/.local/share",
        ])
        XCTAssertNotEqual(world.home.path, NSHomeDirectory(), "not the real home")
    }

    func testAClientWithoutAStubCanNeverFindABinary() {
        let client = world.client(stub: nil)
        XCTAssertNil(client.resolveBinary(), "no bundle, no PATH, no Homebrew prefixes: a real symbrain is unreachable")
        XCTAssertTrue(client.locator.searchPATH.isEmpty)
        XCTAssertTrue(client.locator.extraDirectories.isEmpty)
    }

    /// The preferences go to a file the test owns; the real preferences folder
    /// gets nothing. A new `UserDefaults` for the same domain reads the value
    /// back from that file.
    func testPreferencesAreWrittenToTheOwnedFileNotToTheRealPreferencesFolder() throws {
        let defaults = world.defaults()
        defaults.set("sentinel", forKey: "isolation.sentinel")
        defaults.synchronize()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: world.defaultsPlist.path),
            "expected \(world.defaultsPlist.path)")
        XCTAssertEqual(UserDefaults(suiteName: world.defaultsDomain)?.string(forKey: "isolation.sentinel"), "sentinel")
        let realPrefs = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Preferences")
        let leaked = (try? FileManager.default.contentsOfDirectory(atPath: realPrefs.path))?
            .filter { $0.contains("isolated-world-") } ?? []
        XCTAssertEqual(leaked, [], "no plist of this world in the real preferences folder")
    }
}
