import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// The probe's process handling (review I3): output and exit status, and above
/// all that a cancelled, superseded or timed-out probe leaves no process
/// behind, even one that ignores SIGTERM or started children of its own.
/// Stub scripts only; the pid files tell which processes must be gone.
@MainActor
final class ProbeProcessTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []
    private var pids: [Int32] = []

    override func tearDown() async throws {
        // Whatever a failed test left running.
        for pid in pids { kill(pid, SIGKILL) }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        pids = []
        folders = []
        suites = []
        try await super.tearDown()
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "probe-process-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private func makeScript(in folder: URL, _ body: String) throws -> URL {
        let url = folder.appending(path: "symbrain")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeDefaults() -> UserDefaults {
        let name = "probe-process-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func readPid(_ file: URL, within seconds: Double = 5) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8),
                let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                pids.append(pid)
                return pid
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("the stub never wrote \(file.lastPathComponent)")
    }

    private func isGone(_ pid: Int32, within seconds: Double) async -> Bool {
        await BrainConnectionTests.waitUntilGone(pid: pid, within: seconds)
    }

    // MARK: - Output

    func testCollectsStdoutStderrAndExitStatus() async throws {
        let script = try makeScript(in: try makeFolder(), "echo out; echo err >&2; exit 3")
        let result = try await ProbeProcess.run(executable: script, arguments: [])
        XCTAssertEqual(result.status, 3)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "out\n")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "err\n")
        XCTAssertFalse(result.truncated)
    }

    func testPassesArgumentsAndEnvironmentAndNoStdin() async throws {
        let script = try makeScript(in: try makeFolder(), "echo \"$1 $2 $PROBE_VALUE\"; cat | wc -c")
        let result = try await ProbeProcess.run(
            executable: script, arguments: ["doctor", "--json"], environment: ["PROBE_VALUE": "v", "PATH": "/usr/bin:/bin"])
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        XCTAssertEqual(lines, ["doctor --json v", "0"])
    }

    func testAnOutputOverTheLimitIsTruncatedAndTheProcessEnds() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "echo $$ > '\(pidFile.path)'\nyes | head -c 5000000; sleep 30")
        let result = try await ProbeProcess.run(executable: script, arguments: [], maxOutputBytes: 1000)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.stdout.count, 1000)
        let pid = try await readPid(pidFile)
        let gone = await isGone(pid, within: 5)
        XCTAssertTrue(gone)
    }

    func testAMissingExecutableFailsToSpawn() async {
        do {
            _ = try await ProbeProcess.run(executable: URL(fileURLWithPath: "/nonexistent/symbrain"), arguments: [])
            XCTFail("expected a spawn failure")
        } catch let failure as ProbeProcess.SpawnFailure {
            XCTAssertEqual(failure.code, ENOENT)
        } catch {
            XCTFail("\(error)")
        }
    }

    // MARK: - Cancellation

    /// A process that ignores SIGTERM is killed after the grace period.
    func testCancellingKillsAProcessThatIgnoresSigterm() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "trap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 1; done")
        let task = Task { try await ProbeProcess.run(executable: script, arguments: [], grace: .milliseconds(300)) }
        let pid = try await readPid(pidFile)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled run must throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let gone = await isGone(pid, within: 5)
        XCTAssertTrue(gone, "pid \(pid) survived cancellation")
    }

    /// A process that exits on SIGTERM does not have to wait for the grace period.
    func testCancellingStopsACooperativeProcessAtOnce() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "echo $$ > '\(pidFile.path)'\nwhile :; do sleep 1; done")
        let task = Task { try await ProbeProcess.run(executable: script, arguments: [], grace: .seconds(30)) }
        let pid = try await readPid(pidFile)
        let started = Date()
        task.cancel()
        _ = try? await task.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        let gone = await isGone(pid, within: 3)
        XCTAssertTrue(gone)
    }

    /// Descendants go with the leader, also the ones that ignore SIGTERM.
    func testCancellingRemovesTheWholeProcessGroup() async throws {
        let folder = try makeFolder()
        let leaderFile = folder.appending(path: "leader")
        let childFile = folder.appending(path: "child")
        let script = try makeScript(
            in: folder,
            "trap '' TERM\necho $$ > '\(leaderFile.path)'\n(trap '' TERM; sleep 600) &\necho $! > '\(childFile.path)'\nwait")
        let task = Task { try await ProbeProcess.run(executable: script, arguments: [], grace: .milliseconds(300)) }
        let leader = try await readPid(leaderFile)
        let child = try await readPid(childFile)
        task.cancel()
        _ = try? await task.value
        let leaderGone = await isGone(leader, within: 5)
        let childGone = await isGone(child, within: 5)
        XCTAssertTrue(leaderGone, "leader \(leader)")
        XCTAssertTrue(childGone, "child \(child) outlived its leader")
    }

    /// A normal exit with a leftover background process: nothing stays behind
    /// and the run does not wait for it.
    func testALeftoverBackgroundProcessIsRemovedAtExit() async throws {
        let folder = try makeFolder()
        let childFile = folder.appending(path: "child")
        let script = try makeScript(in: folder, "(trap '' TERM; sleep 600) &\necho $! > '\(childFile.path)'\necho done")
        let started = Date()
        let result = try await ProbeProcess.run(executable: script, arguments: [])
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "done\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the run must not wait for the leftover")
        let child = try await readPid(childFile)
        let gone = await isGone(child, within: 5)
        XCTAssertTrue(gone)
    }

    func testACancelledTaskDoesNotStartAProcess() async throws {
        let folder = try makeFolder()
        let marker = folder.appending(path: "ran")
        let script = try makeScript(in: folder, "touch '\(marker.path)'")
        let task = Task {
            try await Task.sleep(for: .seconds(30))
            return try await ProbeProcess.run(executable: script, arguments: [])
        }
        task.cancel()
        _ = try? await task.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - Through the probe

    /// The probe times out on a hung symbrain: failed outcome within the
    /// bound, and the process is gone afterwards.
    func testATimedOutProbeKillsAHungSymbrain() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "trap '' TERM\necho $$ > '\(pidFile.path)'\nsleep 600")
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults, timeout: .milliseconds(500))
        let brain = BrainConnection(defaults: defaults, probe: probe)
        brain.apply(binaryPath: script.path)
        let started = Date()
        await brain.refreshDetection().value
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        guard case .failed? = probe.outcome else { return XCTFail("\(String(describing: probe.outcome))") }
        let pid = try await readPid(pidFile)
        let gone = await isGone(pid, within: 8)
        XCTAssertTrue(gone, "the hung symbrain (pid \(pid)) is still running after the timeout")
    }

    /// A superseded probe stops its process at once; the newer one answers.
    func testASupersededProbeTerminatesItsProcess() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "echo $$ > '\(pidFile.path)'\nsleep 600")
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults, timeout: .seconds(60))
        let brain = BrainConnection(defaults: defaults, probe: probe)
        brain.apply(binaryPath: script.path)
        let first = brain.refreshDetection()
        let pid = try await readPid(pidFile)
        let newer = probe.refresh { [AgentsProbe.Harness(name: "Cursor", configFound: true)] }
        await newer.value
        await first.value
        let gone = await isGone(pid, within: 8)
        XCTAssertTrue(gone, "the superseded probe's symbrain (pid \(pid)) is still running")
        XCTAssertEqual(probe.outcome, .detected(["Cursor"]))
    }

    /// Changing the path stops a probe that is still running for the old one.
    func testApplyingAPathStopsTheRunningProbe() async throws {
        let folder = try makeFolder()
        let pidFile = folder.appending(path: "pid")
        let script = try makeScript(in: folder, "echo $$ > '\(pidFile.path)'\nsleep 600")
        let defaults = makeDefaults()
        // Mode `on`: a changed path does not start a new probe (under `automatic` it
        // does, against the new path), so the test sees only the stopped one.
        defaults.set(AgentsAreaMode.on.rawValue, forKey: AgentsPreferenceKey.areaMode)
        let probe = AgentsProbe(defaults: defaults, timeout: .seconds(60))
        let brain = BrainConnection(defaults: defaults, probe: probe)
        brain.apply(binaryPath: script.path)
        brain.refreshDetection()
        let pid = try await readPid(pidFile)
        XCTAssertTrue(probe.isChecking)
        brain.apply(binaryPath: "")
        XCTAssertFalse(probe.isChecking)
        let gone = await isGone(pid, within: 8)
        XCTAssertTrue(gone, "pid \(pid)")
    }

    func testTheRealDoctorReportIsDecodedFromTheProcess() async throws {
        let script = try makeScript(
            in: try makeFolder(),
            "echo '{\"config_dir\":{\"path\":\"/c\",\"exists\":true},\"data_dir\":{\"path\":\"/d\",\"exists\":true},\"cache_dir\":{\"path\":\"/x\",\"exists\":true},\"config\":{\"path\":\"/c/config.toml\",\"exists\":true,\"parsed\":true},\"servers\":[],\"profiles\":[],\"harnesses\":[{\"name\":\"Codex CLI\",\"config_path\":\"/h\",\"config_found\":true,\"config_parsed\":true,\"supports_mcp_install\":true,\"installed\":false,\"profile_exists\":false,\"profile_missing\":false}]}'")
        let report = try await BrainConnection.doctorReport(binary: script)
        XCTAssertEqual(AgentsProbe.harnesses(in: report), [AgentsProbe.Harness(name: "Codex CLI", configFound: true)])
    }

    func testAFailingDoctorAndBrokenJSONAreErrors() async throws {
        let failing = try makeScript(in: try makeFolder(), "echo boom >&2; exit 2")
        do {
            _ = try await BrainConnection.doctorReport(binary: failing)
            XCTFail("exit 2 must throw")
        } catch CLIRunnerError.executionFailed(let code, let stderr) {
            XCTAssertEqual(code, 2)
            XCTAssertEqual(stderr, "boom")
        }
        let broken = try makeScript(in: try makeFolder(), "echo '{not json'")
        do {
            _ = try await BrainConnection.doctorReport(binary: broken)
            XCTFail("broken JSON must throw")
        } catch CLIRunnerError.invalidJSON {
        }
    }

    // MARK: - Hardening (A2.2 re-review N1)

    /// The parent's pipe ends are close-on-exec: another spawn in the app that
    /// does not use CLOEXEC_DEFAULT must not inherit them and keep a pipe open.
    func testTheParentPipeEndsAreCloseOnExec() async throws {
        let script = try makeScript(in: try makeFolder(), "sleep 1")
        let child = try ProbeProcess.Child.spawn(
            executable: script.path, arguments: [], environment: ProcessInfo.processInfo.environment)
        defer {
            child.signalGroup(SIGKILL)
        }
        for (name, fd) in [("stdout", child.stdoutFD), ("stderr", child.stderrFD)] {
            let flags = fcntl(fd, F_GETFD)
            XCTAssertNotEqual(flags, -1, name)
            XCTAssertNotEqual(flags & FD_CLOEXEC, 0, "\(name) read end is not close-on-exec")
        }
        _ = await child.wait()
        close(child.stdoutFD)
        close(child.stderrFD)
    }

    /// The group is signalled only while the leader is not yet reaped, and the
    /// flag flips after the reap: a SIGKILL that arrives late is a no-op and
    /// can never reach a recycled pid.
    func testALateSignalAfterTheExitIsHarmless() async throws {
        let script = try makeScript(in: try makeFolder(), "exit 0")
        let child = try ProbeProcess.Child.spawn(
            executable: script.path, arguments: [], environment: ProcessInfo.processInfo.environment)
        let status = await child.wait()
        XCTAssertEqual(status, 0)
        close(child.stdoutFD)
        close(child.stderrFD)
        child.signalGroup(SIGKILL)  // after the reap: must do nothing
        child.terminateThenKill(after: .milliseconds(50))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(kill(child.pid, 0), -1)
        XCTAssertEqual(errno, ESRCH, "no process is left under that pid")
    }

    func testAboundedOperationEndsAtTheTimeoutWithoutResumingTwice() async throws {
        do {
            _ = try await ProbeProcess.bounded(timeout: .milliseconds(100)) { () async throws -> Int in
                try await Task.sleep(for: .seconds(5))
                return 1
            }
            XCTFail("expected a timeout")
        } catch is ProbeProcess.TimedOut {
        }
        // A cancelled timer does not fall through to the timeout.
        let value = try await ProbeProcess.bounded(timeout: .seconds(5)) { () async throws -> Int in 7 }
        XCTAssertEqual(value, 7)
    }
}
