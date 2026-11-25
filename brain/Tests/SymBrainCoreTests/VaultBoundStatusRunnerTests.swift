import Darwin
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
                arguments: ["-c", "sleep 30"],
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
                arguments: ["-c", "sleep 30"],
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
