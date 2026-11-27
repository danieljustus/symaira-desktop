import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// When the probe may run on its own (review I3): not while one is running,
/// not right after a failure (backoff, capped), and again after an answer or
/// a changed setting; plus the status line that must not flicker (M6) and
/// what Settings says about a failure (M4).
@MainActor
final class AgentsProbePolicyTests: XCTestCase {
    private var suites: [String] = []
    private var folders: [URL] = []

    override func tearDown() async throws {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        suites = []
        folders = []
        try await super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "probe-policy-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func makeScript(_ body: String, named name: String = "symbrain") throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "probe-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let url = folder.appending(path: name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Backoff

    func testTheRetryDelayDoublesAndIsCapped() {
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 0), 0)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 1), 60)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 2), 120)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 3), 240)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 4), 480)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 5), 600)
        XCTAssertEqual(AgentsProbe.retryDelay(afterFailures: 50), 600)
    }

    func testAFailureWaitsOutItsBackoffBeforeTheNextAutomaticProbe() async {
        let clock = Clock()
        let probe = AgentsProbe(defaults: makeDefaults(), now: { clock.now })
        XCTAssertTrue(probe.isDueForAutomaticRefresh(), "never checked")

        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "boom") }.value
        XCTAssertEqual(probe.consecutiveFailures, 1)
        XCTAssertFalse(probe.isDueForAutomaticRefresh(), "no new probe on the next activation")
        clock.now.addTimeInterval(59)
        XCTAssertFalse(probe.isDueForAutomaticRefresh())
        clock.now.addTimeInterval(2)
        XCTAssertTrue(probe.isDueForAutomaticRefresh(), "after the first delay")

        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "boom") }.value
        XCTAssertEqual(probe.consecutiveFailures, 2)
        clock.now.addTimeInterval(119)
        XCTAssertFalse(probe.isDueForAutomaticRefresh(), "the second delay is twice as long")
        clock.now.addTimeInterval(2)
        XCTAssertTrue(probe.isDueForAutomaticRefresh())
    }

    func testAnAnswerAndASettingsChangeResetTheBackoff() async {
        let clock = Clock()
        let probe = AgentsProbe(defaults: makeDefaults(), now: { clock.now })
        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "x") }.value
        XCTAssertFalse(probe.isDueForAutomaticRefresh())
        probe.resetBackoff()
        XCTAssertEqual(probe.consecutiveFailures, 0)
        XCTAssertTrue(probe.isDueForAutomaticRefresh())

        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "x") }.value
        await probe.refresh { [] }.value
        XCTAssertEqual(probe.consecutiveFailures, 0, "an answer resets it")
        XCTAssertNil(probe.lastFailureAt)
        // `symbrain` missing is an answer too.
        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "x") }.value
        await probe.refresh { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }.value
        XCTAssertEqual(probe.consecutiveFailures, 0)
    }

    func testATimeoutCountsAsAFailureAndACancellationDoesNot() async {
        let probe = AgentsProbe(defaults: makeDefaults(), timeout: .milliseconds(50))
        await probe.refresh { try await Task.sleep(for: .seconds(5)); return [] }.value
        XCTAssertEqual(probe.consecutiveFailures, 1)
        await probe.refresh { throw CancellationError() }.value
        XCTAssertEqual(probe.consecutiveFailures, 1, "a cancelled probe says nothing about the CLI")
    }

    /// A failure keeps the last answer and its time; only a new answer replaces them.
    func testAFailureLeavesTheCachedAnswerAndItsTimestamp() async {
        let clock = Clock()
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults, now: { clock.now })
        await probe.refresh { [AgentsProbe.Harness(name: "Cursor", configFound: true)] }.value
        let answeredAt = probe.detectedAt
        XCTAssertEqual(answeredAt, clock.now)
        clock.now.addTimeInterval(7200)
        await probe.refresh { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "x") }.value
        XCTAssertTrue(probe.detected)
        XCTAssertEqual(probe.detectedAt, answeredAt)
        XCTAssertEqual(defaults.object(forKey: "agents.detectedAt") as? Date, answeredAt)
        guard case .failed? = probe.outcome else { return XCTFail("\(String(describing: probe.outcome))") }
        XCTAssertEqual(probe.lastFailureAt, clock.now)
    }

    // MARK: - In flight

    func testNoSecondDoctorRunsWhileOneIsInFlight() async throws {
        let counter = FileManager.default.temporaryDirectory.appending(path: "probe-count-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: counter) }
        let script = try makeScript(
            "echo x >> '\(counter.path)'\nsleep 1\necho '{\"config_dir\":{\"path\":\"/c\",\"exists\":true},\"data_dir\":{\"path\":\"/d\",\"exists\":true},\"cache_dir\":{\"path\":\"/x\",\"exists\":true},\"config\":{\"path\":\"/c/config.toml\",\"exists\":true,\"parsed\":true},\"servers\":[],\"profiles\":[],\"harnesses\":[]}'")
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults)
        let brain = BrainConnection(defaults: defaults, probe: probe)
        brain.apply(binaryPath: script.path)
        let first = brain.refreshDetection()
        let second = brain.refreshDetection()
        let third = brain.refreshDetection()
        XCTAssertTrue(probe.isChecking)
        XCTAssertFalse(probe.isDueForAutomaticRefresh(), "activation does not start one while one runs")
        await first.value
        await second.value
        await third.value
        let runs = (try? String(contentsOf: counter, encoding: .utf8))?.split(separator: "\n").count ?? 0
        XCTAssertEqual(runs, 1, "one doctor for three requests")
        XCTAssertEqual(probe.outcome, .noHarness)
    }

    func testCancelStopsTheProbeWithoutAResult() async {
        let probe = AgentsProbe(defaults: makeDefaults(), timeout: .seconds(30))
        let started = expectation(description: "started")
        let observed = expectation(description: "operation cancelled")
        let task = probe.refresh {
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch {
                observed.fulfill()
                throw error
            }
            return []
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(probe.isChecking)
        probe.cancel()
        XCTAssertFalse(probe.isChecking)
        await fulfillment(of: [observed], timeout: 2)
        await task.value
        XCTAssertNil(probe.outcome)
        XCTAssertEqual(probe.consecutiveFailures, 0)
    }

    // MARK: - Status line

    func testTheStatusKeepsItsLastStateWhileABackgroundRefreshRuns() async throws {
        let script = try makeScript(
            "sleep 0.6\necho '{\"tool\":\"symbrain\",\"version\":\"1.2.3\",\"schema_version\":1}'")
        let client = SymBrainClient(
            userOverride: script, searchPATH: "", extraDirectories: [], bundle: nil)
        let status = AppStatus()
        XCTAssertEqual(status.state, .checking, "the first load shows checking")
        await status.refresh(client: client)
        XCTAssertEqual(status.state, .ready(version: "1.2.3"))

        let background = Task { await status.refresh(client: client) }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(status.state, .ready(version: "1.2.3"), "no flicker to checking")
        await background.value
        XCTAssertEqual(status.state, .ready(version: "1.2.3"))

        let explicit = Task { await status.refresh(client: client, showsChecking: true) }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(status.state, .checking, "an explicit refresh shows it")
        await explicit.value
    }

    func testAChangedPathShowsCheckingAndALaterRefreshDoesNot() async throws {
        let script = try makeScript(
            "sleep 0.5\necho '{\"tool\":\"symbrain\",\"version\":\"1.2.3\",\"schema_version\":1}'")
        let defaults = makeDefaults()
        let brain = BrainConnection(defaults: defaults, probe: AgentsProbe(defaults: defaults))
        brain.apply(binaryPath: script.path)
        await brain.refreshStatus()
        XCTAssertEqual(brain.status.state, .ready(version: "1.2.3"))
        let again = Task { await brain.refreshStatus() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(brain.status.state, .ready(version: "1.2.3"))
        await again.value
        brain.apply(binaryPath: script.path + "")
        let changed = Task { await brain.refreshStatus() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(brain.status.state, .checking, "a new path is checked visibly")
        await changed.value
    }

    // MARK: - Failure guidance (STATE-3)

    func testAFailedStateNamesTheCauseAndTheNextStep() async throws {
        let script = try makeScript("echo 'unknown flag' >&2\nexit 3")
        let client = SymBrainClient(userOverride: script, searchPATH: "", extraDirectories: [], bundle: nil)
        let status = AppStatus()
        XCTAssertNil(status.guidance)
        await status.refresh(client: client)
        guard case .failed(let cause) = status.state else {
            return XCTFail("expected failed, got \(status.state)")
        }
        let text = try XCTUnwrap(status.guidance)
        XCTAssertTrue(text.contains(cause.trimmingCharacters(in: CharacterSet(charactersIn: "."))), "cause: \(text)")
        XCTAssertTrue(text.contains("symaira agents version"), "next step: \(text)")
        XCTAssertFalse(text.contains(".."), text)
        XCTAssertEqual(status.label, "CLI not responding")
    }

    // MARK: - Status through the bounded runner (A2.2 re-review N2)

    /// `symbrain version` runs through `ProbeProcess` too: a binary that ignores
    /// SIGTERM and hangs ends as "not responding" within the bound, and its
    /// process is gone afterwards (CLIRunner would wait for it forever).
    func testAHungVersionCallEndsFailedAndTheProcessIsKilled() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appending(path: "status-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let script = try makeScript("trap '' TERM\necho $$ > '\(pidFile.path)'\nsleep 30\nsleep 30")
        let client = SymBrainClient(userOverride: script, searchPATH: "", extraDirectories: [], bundle: nil)
        let status = AppStatus(timeout: .milliseconds(400))
        let started = Date()
        await status.refresh(client: client)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "the refresh ends at the bound, it does not wait for the process")
        guard case .failed(let cause) = status.state else { return XCTFail("expected failed, got \(status.state)") }
        XCTAssertTrue(cause.contains("did not respond"), cause)
        XCTAssertEqual(status.label, "CLI not responding")

        let pid = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = await BrainConnectionTests.waitUntilGone(pid: pid, within: 6)
        if !gone { kill(pid, SIGKILL) }
        XCTAssertTrue(gone, "the hung symbrain is killed after the grace period")
    }

    func testAMissingBinaryIsTheMissingStateAndNoProcessRuns() async {
        let client = SymBrainClient(userOverride: nil, searchPATH: "", extraDirectories: [], bundle: nil)
        let status = AppStatus()
        await status.refresh(client: client)
        XCTAssertEqual(status.state, .missing)
    }
}
