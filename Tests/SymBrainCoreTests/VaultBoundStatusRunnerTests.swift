import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
import SymairaCLIRunner
@testable import SymBrainCore

/// B1: the executed code is bound to the validated identity.
///
/// These tests spawn real, harmless processes (`/bin/echo`, `/bin/sh`) so the
/// suspended-spawn → validate → resume ordering is exercised for real. The
/// validator is injected, because a fixture cannot be signed with the Symaira
/// Team; the production validator's own refusal is asserted separately against
/// this test process.
@Suite(.serialized, .enabled(if: {
    if #available(macOS 27, *) { return true }
    return false
}(), "Atomic close-on-exec pipes require macOS 27"))
struct VaultBoundStatusRunnerTests {

    private static func identity(cdhash: String = "fixture-cdhash") -> VaultCodeIdentity {
        VaultCodeIdentity(
            path: "/bin/sh",
            cdhash: cdhash,
            teamIdentifier: VaultBinaryPin.teamIdentifier,
            identifier: VaultBinaryPin.toolIdentifier
        )
    }

    private static func binary(_ path: String, identity: VaultCodeIdentity?) -> VaultPinnedBinary {
        VaultPinnedBinary(path: path, requestedPath: path, identity: identity)
    }

    /// Records the pids it was asked about and answers from a counter.
    private final class ScriptedValidator: VaultRunningCodeValidating, Sendable {
        private let answers: Mutex<[Bool]>
        private let pids = Mutex<[Int32]>([])
        private let expectations = Mutex<[VaultCodeIdentity]>([])

        init(_ answers: [Bool]) {
            self.answers = Mutex(answers)
        }

        var seenPIDs: [Int32] { pids.withLock { $0 } }
        var seenIdentities: [VaultCodeIdentity] { expectations.withLock { $0 } }

        func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool {
            pids.withLock { $0.append(pid) }
            expectations.withLock { $0.append(expected) }
            return answers.withLock { $0.isEmpty ? false : $0.removeFirst() }
        }
    }

    // MARK: - The child runs only after it was validated

    @Test func theOutputOfTheValidatedChildIsReturned() async throws {
        let validator = ScriptedValidator([true])
        let runner = VaultBoundStatusRunner(validator: validator)
        let result = try await runner.run(
            binary: Self.binary("/bin/echo", identity: Self.identity()),
            arguments: ["hello"],
            timeout: 5
        )

        #expect(result.stdoutText == "hello")
        #expect(result.exitCode == 0)
        #expect(!result.isTruncated)
        // Exactly one child was validated, before its output existed.
        #expect(validator.seenPIDs.count == 1)
        #expect(validator.seenIdentities == [Self.identity()])
    }

    /// The decisive test: a child whose running code object does not match is
    /// stopped while it is still suspended, so it never executes a single
    /// instruction and its output is never read.
    @Test func aRejectedChildIsStoppedBeforeItRuns() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bound-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")

        let validator = ScriptedValidator([false])
        let runner = VaultBoundStatusRunner(validator: validator)
        do {
            _ = try await runner.run(
                binary: Self.binary("/bin/sh", identity: Self.identity()),
                arguments: ["-c", "printf ran > \(marker.path); printf 'not-validated'"],
                timeout: 5
            )
            Issue.record("a rejected child must not produce a result")
        } catch let error as VaultBindingError {
            #expect(error == .bindingRejected)
        }

        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(validator.seenPIDs.count == 1)
    }

    @Test func aBinaryWithoutAValidatedIdentityIsNeverStarted() async throws {
        let validator = ScriptedValidator([true])
        let runner = VaultBoundStatusRunner(validator: validator)
        do {
            _ = try await runner.run(
                binary: Self.binary("/bin/echo", identity: nil),
                arguments: ["hello"],
                timeout: 5
            )
            Issue.record("a binary without a code identity must not run")
        } catch let error as VaultBindingError {
            #expect(error == .identityUnavailable)
        }
        #expect(validator.seenPIDs.isEmpty)
    }

    // MARK: - Ordinary process plumbing

    @Test func aNonZeroExitIsReportedWithoutAnError() async throws {
        let runner = VaultBoundStatusRunner(validator: ScriptedValidator([true]))
        let result = try await runner.run(
            binary: Self.binary("/bin/sh", identity: Self.identity()),
            arguments: ["-c", "printf problem >&2; exit 3"],
            timeout: 5
        )
        #expect(result.exitCode == 3)
        #expect(result.stderrText == "problem")
    }

    @Test func outputBeyondTheLimitIsMarkedTruncated() async throws {
        let runner = VaultBoundStatusRunner(
            validator: ScriptedValidator([true]),
            maxOutputBytes: 128
        )
        let result = try await runner.run(
            binary: Self.binary("/bin/sh", identity: Self.identity()),
            arguments: ["-c", "yes a | head -c 4096"],
            timeout: 5
        )
        #expect(result.isTruncated)
        #expect(result.stdout.count == 128)
    }

    @Test func aChildThatOutlivesTheDeadlineIsTerminated() async throws {
        let runner = VaultBoundStatusRunner(validator: ScriptedValidator([true]))
        let started = ContinuousClock.now
        do {
            _ = try await runner.run(
                binary: Self.binary("/bin/sh", identity: Self.identity()),
                arguments: ["-c", "exec /bin/sleep 30"],
                timeout: 0.3
            )
            Issue.record("a child beyond the deadline must time out")
        } catch let error as CLIRunnerError {
            guard case .timeout = error else {
                Issue.record("expected a timeout, got \(error)")
                return
            }
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(5))
    }

    /// Cancelling the call (a closed page, a superseded refresh) reaps the
    /// child instead of leaving it running.
    @Test func cancellingTheCallTerminatesTheChild() async throws {
        let runner = VaultBoundStatusRunner(validator: ScriptedValidator([true]))
        let call = Task {
            try await runner.run(
                binary: Self.binary("/bin/sh", identity: Self.identity()),
                arguments: ["-c", "exec /bin/sleep 30"],
                timeout: 30
            )
        }
        try? await Task.sleep(for: .milliseconds(150))
        let cancelledAt = ContinuousClock.now
        call.cancel()
        do {
            let result = try await call.value
            Issue.record("a cancelled call must not return a result: \(result.exitCode)")
        } catch is CancellationError {
            // expected
        }
        #expect(ContinuousClock.now - cancelledAt < .seconds(5))
    }

    // MARK: - Deadline and child custody before resume

    @Test func anAlreadyCancelledTaskNeverSpawns() async throws {
        let events = Mutex<[VaultSuspendedLaunch.Event]>([])
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VaultSuspendedLaunch.run(
                path: "/bin/echo", arguments: ["must not run"], timeout: 5, maxOutputBytes: 1024,
                observe: { event in events.withLock { $0.append(event) } },
                validate: { _ in true }
            )
        }
        do {
            _ = try await call.value
            Issue.record("a pre-cancelled call must not return a result")
        } catch is CancellationError {}
        #expect(events.withLock { $0.isEmpty })
    }

    @Test(arguments: [true, false])
    func aBlockedValidatorNeverResumesAfterCancellationOrDeadline(cancel: Bool) async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let validatingPID = Mutex<pid_t?>(nil)
        let events = Mutex<[VaultSuspendedLaunch.Event]>([])
        let started = ContinuousClock.now
        let call = Task {
            try await VaultSuspendedLaunch.run(
                path: "/bin/echo", arguments: ["must not run"], timeout: VaultAccessHandshake.statusTimeout,
                maxOutputBytes: 1024, observe: { event in events.withLock { $0.append(event) } },
                validate: { pid in
                    validatingPID.withLock { $0 = pid }
                    _ = release.wait(timeout: .now() + 12)
                    // Even an eventual approval must never reach SIGCONT.
                    return true
                }
            )
        }
        defer { call.cancel() }
        let readyDeadline = started + .seconds(2)
        while validatingPID.withLock({ $0 == nil }), ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pid = try #require(validatingPID.withLock { $0 })
        let cancelledAt = ContinuousClock.now
        if cancel { call.cancel() }
        do {
            _ = try await call.value
            Issue.record("an outstanding validator must not produce a result")
        } catch is CancellationError {
            #expect(cancel)
        } catch let error as CLIRunnerError {
            #expect(!cancel)
            guard case .timeout(seconds: 5) = error else {
                Issue.record("expected exactly the status timeout")
                return
            }
        }
        if cancel {
            #expect(ContinuousClock.now - cancelledAt < .seconds(1))
        } else {
            let elapsed = ContinuousClock.now - started
            #expect(elapsed >= .seconds(5))
            #expect(elapsed < .milliseconds(5_500))
        }
        let recorded = events.withLock { $0 }
        let signals: [Int32] = recorded.compactMap {
            guard case .signalled(let child, let signal) = $0, child == pid else { return nil }
            return signal
        }
        let statuses: [Int32] = recorded.compactMap {
            guard case .reaped(let child, let status) = $0, child == pid else { return nil }
            return status
        }
        #expect(signals == [SIGKILL])
        #expect(statuses.map { $0 & 0x7f } == [SIGKILL])
        let waited = waitpid(pid, nil, WNOHANG)
        let waitError = errno
        #expect(waited == -1 && waitError == ECHILD)
    }

    @Test func aLateSpawnHandoffStillKillsAndReapsTheChildWithoutResuming() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let heldPID = Mutex<pid_t?>(nil)
        let events = Mutex<[VaultSuspendedLaunch.Event]>([])
        do {
            _ = try await VaultSuspendedLaunch.run(
                path: "/bin/echo", arguments: ["must not run"], timeout: 0.5, maxOutputBytes: 1024,
                observe: { event in
                    events.withLock { $0.append(event) }
                    if case .spawned(let pid) = event {
                        heldPID.withLock { $0 = pid }
                        _ = release.wait(timeout: .now() + 5)
                    }
                }, validate: { _ in
                    Issue.record("a late spawn must not enter validation")
                    return true
                }
            )
            Issue.record("the spawn budget must include the spawn handoff")
        } catch let error as CLIRunnerError {
            guard case .timeout(seconds: 0.5) = error else {
                Issue.record("expected the original spawn deadline")
                return
            }
        }
        let pid = try #require(heldPID.withLock { $0 })
        release.signal()
        let cleanupDeadline = ContinuousClock.now + .seconds(1)
        var reaped = false
        repeat {
            reaped = events.withLock { recorded in
                recorded.contains {
                    guard case .reaped(let child, let status) = $0 else { return false }
                    return child == pid && (status & 0x7f) == SIGKILL
                }
            }
            if !reaped { try await Task.sleep(for: .milliseconds(5)) }
        } while !reaped && ContinuousClock.now < cleanupDeadline
        #expect(reaped)
        let signals: [Int32] = events.withLock { recorded in
            recorded.compactMap {
                guard case .signalled(let child, let signal) = $0, child == pid else { return nil }
                return signal
            }
        }
        #expect(signals == [SIGKILL])
    }

    @Test func bothPipesDrainBeyondKernelCapacityAndKeepOnlyTheirCaps() async throws {
        let result = try await VaultSuspendedLaunch.run(
            path: "/bin/sh",
            arguments: ["-c", "for i in 1 2 3 4; do /bin/dd if=/dev/zero bs=131072 count=1 2>/dev/null; "
                + "/bin/dd if=/dev/zero bs=131072 count=1 1>&2 2>/dev/null; done"],
            timeout: 5, maxOutputBytes: 128, validate: { _ in true }
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 128)
        #expect(result.stderr.count == 128)
        #expect(result.isTruncated)
    }

    @Test func theChildReceivesOnlyAnAllowlistedEnvironment() async throws {
        let ambient = [
            "DYLD_INSERT_LIBRARIES": "/fixture/nonexistent-test-dylib",
            "DYLD_LIBRARY_PATH": "/fixture/alternate-libraries",
            "SYMVAULT_PASSPHRASE": "fake-vault-passphrase-for-test",
            "SYMVAULT_CONFIG": "/fixture/alternate-config",
            "SYMVAULT_PROFILE": "fixture-alternate-profile",
            "XDG_CONFIG_HOME": "/fixture/alternate-xdg",
            "HOME": "/fixture/alternate-home",
            "PATH": "/fixture/untrusted-bin",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "fixture-locale-poison"
        ]
        // Check envp as well as the child's dump: Apple platform executables
        // may independently strip DYLD_* and conceal accidental forwarding.
        let observed = Mutex<[String]>([])
        let result = try await VaultSuspendedLaunch.run(
            path: "/usr/bin/env", arguments: [], timeout: 5, maxOutputBytes: 4096,
            parentEnvironment: ambient, observe: { event in
                if case .environmentReady(let entries) = event { observed.withLock { $0 = entries } }
            }, validate: { _ in true }
        )
        #expect(result.exitCode == 0)
        #expect(!result.isTruncated)
        let dump = result.stdoutText
        let expected: Set<String> = [
            "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8",
            "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)"
        ]
        #expect(observed.withLock { Set($0) } == expected)
        #expect(Set(dump.split(separator: "\n").map(String.init)) == expected)
        for (name, value) in ambient where name != "LANG" {
            #expect(!dump.contains(value))
            if !["PATH", "HOME", "LC_ALL"].contains(name) { #expect(!dump.contains("\(name)=")) }
        }
    }

    /// The production validator also refuses the actual suspended test child.
    @Test func theProductionRunnerRefusesTheNonSymairaChild() async throws {
        let runner = VaultBoundStatusRunner()
        do {
            _ = try await runner.run(
                binary: Self.binary("/bin/echo", identity: Self.identity()), arguments: ["must not run"], timeout: 5
            )
            Issue.record("the production validator must refuse the test executable")
        } catch let error as VaultBindingError {
            #expect(error == .bindingRejected)
        }
    }

    /// The production validator: this test process is not signed by the Symaira
    /// Team, so the pinned requirement must fail rather than admit anything.
    @Test func theGuestValidatorRefusesCodeThatFailsThePinnedRequirement() {
        let validator = SecCodeGuestValidator()
        #expect(
            !validator.validateRunningChild(
                pid: getpid(),
                expected: Self.identity(cdhash: "0000000000000000000000000000000000000000")
            )
        )
        #expect(!validator.validateRunningChild(pid: -1, expected: Self.identity()))
    }
}
