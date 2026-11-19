import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// The Brain connection of the Desktop app (module plan A2.2): binary lookup
/// with the Desktop-side override key, reachability status and the detection
/// probe, against a stub `symbrain` script. The real binary is never needed
/// and the user's defaults are never touched (an injected suite is used).
@MainActor
final class BrainConnectionTests: XCTestCase {
    private var suites: [String] = []
    private var folders: [URL] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        suites = []
        folders = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "brain-connection-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    /// A stub `symbrain` that answers `version --json` and `doctor --json`.
    private func makeStub(harnessFound: Bool) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "brain-connection-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let script = folder.appending(path: "symbrain")
        let body = """
            #!/bin/sh
            case "$1" in
            version) echo '{"tool":"symbrain","version":"9.9.9","schema_version":1}' ;;
            doctor) echo '{"config_dir":{"path":"/c","exists":true},"data_dir":{"path":"/d","exists":true},"cache_dir":{"path":"/x","exists":true},"config":{"path":"/c/config.toml","exists":true,"parsed":true},"servers":[],"profiles":[],"harnesses":[{"name":"Claude Code","config_path":"/h","config_found":\(harnessFound),"config_parsed":true,"supports_mcp_install":true,"installed":false,"profile_exists":false,"profile_missing":false}]}' ;;
            *) exit 64 ;;
            esac
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// A client that finds nothing but its override: no PATH, no Homebrew, no bundle.
    private static func isolatedClient(_ path: String) -> SymBrainClient {
        SymBrainClient(
            userOverride: path.isEmpty ? nil : URL(fileURLWithPath: path), searchPATH: "",
            extraDirectories: [], bundle: nil)
    }

    private func makeConnection(defaults: UserDefaults) -> BrainConnection {
        BrainConnection(
            defaults: defaults, probe: AgentsProbe(defaults: defaults),
            clientFactory: { BrainConnectionTests.isolatedClient($0) })
    }

    // MARK: - Lookup

    func testTheDefaultClientSearchesTheBundleAndUsesTheOverride() throws {
        let stub = try makeStub(harnessFound: false)
        let withOverride = BrainConnection.makeClient(overridePath: stub.path)
        XCTAssertEqual(withOverride.locator.userOverride?.path, stub.path)
        XCTAssertEqual(withOverride.resolveBinary()?.path, stub.path)
        for empty in ["", "   ", "\n"] {
            XCTAssertNil(BrainConnection.makeClient(overridePath: empty).locator.userOverride, "'\(empty)'")
        }
    }

    func testTheOverrideKeyIsOwnedByDesktop() throws {
        let defaults = makeDefaults()
        let stub = try makeStub(harnessFound: false)
        let connection = makeConnection(defaults: defaults)
        XCTAssertEqual(connection.binaryPathOverride, "")
        let before = connection.generation
        connection.apply(binaryPath: "  \(stub.path)  ")
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), stub.path)
        XCTAssertNil(defaults.object(forKey: "binaryPathOverride"), "Brain's own key is never written")
        XCTAssertEqual(connection.binaryPathOverride, stub.path)
        XCTAssertEqual(connection.client.locator.userOverride?.path, stub.path)
        XCTAssertEqual(connection.generation, before + 1)

        // The next launch starts from the stored value.
        XCTAssertEqual(makeConnection(defaults: defaults).client.locator.userOverride?.path, stub.path)

        connection.apply(binaryPath: "")
        XCTAssertNil(defaults.object(forKey: "brain.binaryPathOverride"))
        XCTAssertNil(connection.client.locator.userOverride)
        XCTAssertEqual(connection.generation, before + 2)
    }

    // MARK: - Override handling

    /// A relative override must never be executed from the current working
    /// directory (an app started from a terminal would run whatever sits there).
    func testARelativeOverrideIsNeverResolvedAgainstTheWorkingDirectory() throws {
        let stub = try makeStub(harnessFound: false)
        let folder = stub.deletingLastPathComponent()
        let manager = FileManager.default
        let previous = manager.currentDirectoryPath
        XCTAssertTrue(manager.changeCurrentDirectoryPath(folder.path))
        defer { manager.changeCurrentDirectoryPath(previous) }
        for relative in ["symbrain", "./symbrain", "bin/../symbrain"] {
            let client = BrainConnection.makeClient(overridePath: relative)
            XCTAssertNil(client.locator.userOverride, "'\(relative)' must not become \(folder.path)/\(relative)")
        }
    }

    /// A pasted path often carries a trailing newline.
    func testNewlinesAroundTheOverrideAreTrimmed() throws {
        let defaults = makeDefaults()
        let stub = try makeStub(harnessFound: false)
        let connection = makeConnection(defaults: defaults)
        connection.apply(binaryPath: "\n  \(stub.path)\n")
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), stub.path)
        XCTAssertEqual(connection.client.locator.userOverride?.path, stub.path)
    }

    // MARK: - Hung binary

    /// A binary that ignores SIGTERM and hangs: the probe ends within its
    /// bound and the process is gone afterwards (not left running).
    func testAHungSymbrainEndsFailedAndTheProcessIsKilled() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "brain-hang-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let pidFile = folder.appending(path: "pid")
        let script = folder.appending(path: "symbrain")
        try "#!/bin/sh\ntrap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 1; done\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let defaults = makeDefaults()
        let connection = BrainConnection(
            defaults: defaults, probe: AgentsProbe(defaults: defaults, timeout: .milliseconds(600)),
            clientFactory: { BrainConnectionTests.isolatedClient($0) })
        connection.apply(binaryPath: script.path)
        await connection.refreshDetection().value
        guard case .failed? = connection.probe.outcome else {
            return XCTFail("expected failed, got \(String(describing: connection.probe.outcome))")
        }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(pid, SIGKILL) }
        let gone = await Self.waitUntilGone(pid: pid, within: 8)
        XCTAssertTrue(gone, "the hung symbrain (pid \(pid)) is still running")
    }

    /// True once no process with `pid` exists (a zombie counts as existing).
    static func waitUntilGone(pid: Int32, within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    // MARK: - Status

    func testStatusReadyAgainstAStub() async throws {
        let defaults = makeDefaults()
        let connection = makeConnection(defaults: defaults)
        connection.apply(binaryPath: try makeStub(harnessFound: false).path)
        await connection.refreshStatus()
        XCTAssertEqual(connection.status.state, .ready(version: "9.9.9"))
        XCTAssertEqual(connection.status.label, "CLI 9.9.9 connected")
    }

    func testStatusMissingWhenNothingIsFound() async {
        let connection = makeConnection(defaults: makeDefaults())
        XCTAssertEqual(connection.status.state, .checking)
        await connection.refreshStatus()
        XCTAssertEqual(connection.status.state, .missing)
        XCTAssertEqual(connection.status.label, "CLI not found")
    }

    func testStatusFailedWhenTheBinaryMisbehaves() async throws {
        let defaults = makeDefaults()
        let connection = makeConnection(defaults: defaults)
        let broken = FileManager.default.temporaryDirectory
            .appending(path: "brain-broken-\(UUID().uuidString)")
        try "#!/bin/sh\nexit 3\n".write(to: broken, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
        folders.append(broken)
        connection.apply(binaryPath: broken.path)
        await connection.refreshStatus()
        guard case .failed = connection.status.state else {
            return XCTFail("expected failed, got \(connection.status.state)")
        }
        XCTAssertEqual(connection.status.label, "CLI not responding")
    }

    // MARK: - Detection through the real client

    func testDetectionWithAStubThatReportsAHarness() async throws {
        let connection = makeConnection(defaults: makeDefaults())
        connection.apply(binaryPath: try makeStub(harnessFound: true).path)
        await connection.refreshDetection().value
        XCTAssertTrue(connection.probe.detected)
        XCTAssertEqual(connection.probe.outcome, .detected(["Claude Code"]))
    }

    func testDetectionWithAStubThatReportsNoHarness() async throws {
        let connection = makeConnection(defaults: makeDefaults())
        connection.apply(binaryPath: try makeStub(harnessFound: false).path)
        await connection.refreshDetection().value
        XCTAssertFalse(connection.probe.detected)
        XCTAssertEqual(connection.probe.outcome, .noHarness)
    }

    func testMissingSymbrainIsNotAnError() async {
        let connection = makeConnection(defaults: makeDefaults())
        await connection.refreshDetection().value
        XCTAssertFalse(connection.probe.detected)
        XCTAssertEqual(connection.probe.outcome, .binaryMissing)
    }

    /// Launch work: nothing runs while the area cannot be shown, and nothing
    /// runs when the user switched it off.
    func testLaunchProbeRunsOnlyWhenItCanChangeWhatIsShown() {
        XCTAssertTrue(BrainConnection.shouldProbeAtLaunch(mode: .automatic, pagesAvailable: true))
        XCTAssertFalse(BrainConnection.shouldProbeAtLaunch(mode: .automatic, pagesAvailable: false))
        XCTAssertFalse(BrainConnection.shouldProbeAtLaunch(mode: .on, pagesAvailable: true))
        XCTAssertFalse(BrainConnection.shouldProbeAtLaunch(mode: .off, pagesAvailable: true))
    }

    func testTheMissingBinaryHintNamesTheHomebrewInstall() {
        XCTAssertTrue(BrainConnection.installHint.contains("brew install danieljustus/tap/symbrain"))
    }
}
