import Darwin
import Foundation
import Synchronization
import Testing
import SymairaCLIRunner
@testable import SymBrainCore

/// D3 (design r9 §7.4 D3/D5): value release, bounded display and capability
/// gating. Values used here are canaries: they must never reach a logger, an
/// error description or a second CLI call.
struct VaultValueReleaseTests {
    static let canary = "CANARY-D3-DO-NOT-LOG-7f4c"
    static let version = "9f2c1d"
    static let path = "work/github"

    // MARK: - Fakes

    final class RecordingLogger: VaultValueLogging, Sendable {
        private let records = Mutex<[String]>([])
        var messages: [String] { records.withLock { $0 } }
        func record(_ event: VaultValueEvent) { records.withLock { $0.append(event.message) } }
    }

    private final class FakeRunner: VaultBoundValueRunning, Sendable {
        private let stdout: String
        private let exitCode: Int32
        init(stdout: String, exitCode: Int32 = 0) {
            self.stdout = stdout
            self.exitCode = exitCode
        }
        func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult {
            CLIResult(stdout: Data(stdout.utf8), stderr: Data("ignored stderr".utf8),
                      exitCode: exitCode, isTruncated: false)
        }
    }

    @MainActor
    private final class FakeValueClient: VaultValueOperating, Sendable {
        enum Outcome { case reveal(VaultReleasedValue), totp(VaultReleasedValue), failure(any Error) }
        let outcome: Outcome
        var revealCalls = 0
        var totpCalls = 0
        init(_ outcome: Outcome) { self.outcome = outcome }
        func reveal(path: String, field: String, version: String, profile: String?) async throws -> VaultReleasedValue {
            revealCalls += 1
            return try resolved(path: path, field: field, version: version)
        }
        func totp(path: String, version: String, profile: String?) async throws -> VaultReleasedValue {
            totpCalls += 1
            return try resolved(path: path, field: "totp", version: version)
        }
        private func resolved(path: String, field: String, version: String) throws -> VaultReleasedValue {
            switch outcome {
            case .reveal(let value), .totp(let value): return value
            case .failure(let error): throw error
            }
        }
    }

    @MainActor
    final class EnabledHandshake: VaultAccessChecking {
        let status: VaultAccessStatus
        init(capabilities: Set<VaultAccessCapability> = VaultAccessCapability.required,
             method: String = "touch_id", available: Bool = true, gate: String = "required", presence: Bool = false,
             supportsRecoveryToken: Bool = false) {
            status = VaultAccessStatus(
                schemaVersion: 1, valueGate: gate, approvalMethod: method,
                approvalAvailable: available, capabilities: capabilities, hardeningState: nil, presenceConfigured: presence,
                supportsClipboardRecoveryToken: supportsRecoveryToken
            )
        }
        func perform(profile: String?) async -> VaultValueAccess { .enabled(status) }
    }

    @MainActor
    final class MetadataClient: VaultClientProtocol {
        let detail: VaultEntryDetail
        var locked = false
        var fieldReads = 0
        var unlockCommand: ((String, String, String?) async throws -> Void)?
        var scopedUnlock: VaultClient?
        init(_ detail: VaultEntryDetail) { self.detail = detail }
        var isInstalled: Bool { true }
        func availability(profile: String?) async -> VaultAvailability { locked ? .locked : .ready }
        func version(profile: String?) async throws -> String { "fixture" }
        func unlock(passphrase: String, ttl: String, profile: String?) async throws {
            try await unlockCommand?(passphrase, ttl, profile)
        }
        func unlockForCredentials(passphrase: String, ttl: String, profile: String?) async throws -> VaultClipboardTarget? {
            guard let scopedUnlock else {
                try await unlock(passphrase: passphrase, ttl: ttl, profile: profile)
                return nil
            }
            let target = try await scopedUnlock.unlockForCredentials(passphrase: passphrase, ttl: ttl, profile: profile)
            locked = false
            return target
        }
        func lock(profile: String?) async throws { locked = true }
        func list(profile: String?) async throws -> [VaultEntrySummary] { [] }
        func searchPaths(query: String, profile: String?) async throws -> [VaultEntrySummary] { [] }
        func fields(path: String, profile: String?) async throws -> VaultEntryDetail { fieldReads += 1; return detail }
        func delete(path: String, profile: String?) async throws -> VaultDeleteConfirmation {
            VaultDeleteConfirmation(submittedPath: path, confirmedPath: path, confirmedAbsent: true)
        }
        func intakePreview(files: [URL], profile: String?) async throws -> VaultIntakeResponse {
            VaultIntakeResponse(importID: nil, results: [])
        }
        func intakeStage(files: [URL], ocrTexts: [URL: URL], moveToTrash: Bool, profile: String?) async throws -> VaultIntakeResponse {
            VaultIntakeResponse(importID: "fixture", results: [])
        }
        func intakeReviewBatches(profile: String?) async throws -> [String] { [] }
        func intakePromote(importID: String, overwrite: Bool, profile: String?) async throws {}
    }

    private static func detail() -> VaultEntryDetail {
        VaultEntryDetail(
            path: path, version: version, fieldCount: 2,
            fields: [VaultFieldDescriptor(name: "password", kind: "string", revealable: true),
                     VaultFieldDescriptor(name: "totp", kind: "totp", revealable: true)]
        )
    }

    private static func revealValue(field: String = "password") -> VaultReleasedValue {
        VaultReleasedValue(operation: .reveal, path: path, field: field,
                           version: version, text: canary)
    }

    private static func totpValue(remaining: Int = 12) -> VaultReleasedValue {
        VaultReleasedValue(operation: .totp, path: path, field: "totp",
                           version: version, text: "123456", period: 30, remaining: remaining)
    }

    private static func revealJSON(_ value: String = canary) -> String {
        "{\"schema_version\":1,\"path\":\"\(path)\",\"field\":\"password\",\"version\":\"\(version)\",\"value\":\"\(value)\",\"req_id\":\"apr-test\"}"
    }

    // MARK: - Parsing and no value sinks

    @Test func theCanaryIsReleasedButNeverLoggedOrNamedInAnError() async throws {
        let logger = RecordingLogger()
        let result = CLIResult(stdout: Data(Self.revealJSON().utf8), stderr: Data("ignored".utf8),
                               exitCode: 0, isTruncated: false)
        let released = try VaultValueClient.parse(
            result, operation: .reveal, expectedPath: Self.path,
            expectedField: "password", expectedVersion: Self.version
        )
        #expect(released.text == VaultValueReleaseTests.canary)
        logger.record(.released("reveal"))
        #expect(logger.messages.allSatisfy { !$0.contains(VaultValueReleaseTests.canary) })

        // A valid JSON envelope with the wrong field is a code-only refusal;
        // neither the result nor its description may carry the canary.
        let wrong = CLIResult(stdout: Data(Self.revealJSON().replacingOccurrences(of: "\"password\"", with: "\"other\"").utf8),
                              stderr: Data(VaultValueReleaseTests.canary.utf8), exitCode: 0, isTruncated: false)
        do {
            _ = try VaultValueClient.parse(
                wrong, operation: .reveal, expectedPath: Self.path,
                expectedField: "password", expectedVersion: Self.version
            )
            Issue.record("a mismatched field must not return a value")
        } catch let error as VaultValueError {
            #expect(!error.errorDescription!.contains(VaultValueReleaseTests.canary))
            logger.record(.failed(error.code))
        }
        #expect(logger.messages.allSatisfy { !$0.contains(VaultValueReleaseTests.canary) })
    }

    @Test func aCliRefusalKeepsOnlyItsCodeAndExitStatus() throws {
        let json = "{\"schema_version\":1,\"error\":{\"code\":\"approval_denied\",\"exit_code\":5,\"message\":\"\(VaultValueReleaseTests.canary)\"}}"
        let result = CLIResult(stdout: Data(json.utf8), stderr: Data(VaultValueReleaseTests.canary.utf8), exitCode: 5, isTruncated: false)
        do {
            _ = try VaultValueClient.parse(
                result, operation: .reveal, expectedPath: Self.path,
                expectedField: "password", expectedVersion: Self.version
            )
            Issue.record("a refusal must not return a value")
        } catch let error as VaultValueError {
            #expect(error.code == "approval_denied")
            #expect(error.errorDescription?.contains(VaultValueReleaseTests.canary) == false)
        }
    }

    @Test func totpParsesTheCodeAndRemainingSecondsButRefusesAnInvalidPeriod() throws {
        let json = "{\"schema_version\":1,\"path\":\"\(Self.path)\",\"field\":\"totp\",\"version\":\"\(Self.version)\",\"code\":\"123456\",\"period\":30,\"remaining\":12}"
        let result = CLIResult(stdout: Data(json.utf8), stderr: Data(), exitCode: 0, isTruncated: false)
        let value = try VaultValueClient.parse(
            result, operation: .totp, expectedPath: Self.path,
            expectedField: "totp", expectedVersion: Self.version
        )
        #expect(value.text == "123456")
        #expect(value.period == 30)
        #expect(value.remaining == 12)

        let invalid = CLIResult(stdout: Data(json.replacingOccurrences(of: "\"period\":30", with: "\"period\":0").utf8),
                                stderr: Data(), exitCode: 0, isTruncated: false)
        #expect(throws: VaultValueError.self) {
            _ = try VaultValueClient.parse(
                invalid, operation: .totp, expectedPath: Self.path,
                expectedField: "totp", expectedVersion: Self.version
            )
        }
    }

    @Test func theArgumentsBindTheExactPathFieldAndVersionWithAnApprovalTimeout() async throws {
        // The argument builder is exercised through the production client with
        // a fake pin and runner, so no real binary or vault is touched.
        let runner = ArgumentRunner(stdout: Self.revealJSON())
        let pin = VaultValueReleaseTests.acceptingPin()
        let client = VaultValueClient(pin: pin, runner: runner)
        let released = try #require(await client.reveal(
            path: Self.path, field: "password", version: Self.version, profile: nil
        ))
        #expect(released.text == VaultValueReleaseTests.canary)
        #expect(runner.recorded.first == [
            "--color", "never", "access", "reveal", Self.path,
            "--field", "password", "--expect-version", Self.version,
            "--timeout", "60s", "--json"
        ])
        #expect(runner.lastTimeout.withLock { $0 == VaultBoundValueRunner.launchDeadlineSeconds })
    }

    private final class ArgumentRunner: VaultBoundValueRunning, Sendable {
        let arguments = Mutex<[[String]]>([])
        let stdout: String
        let lastTimeout = Mutex<Double>(0)
        init(stdout: String) { self.stdout = stdout }
        var recorded: [[String]] { arguments.withLock { $0 } }
        func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult {
            self.arguments.withLock { $0.append(arguments) }
            lastTimeout.withLock { $0 = timeout }
            return CLIResult(stdout: Data(stdout.utf8), stderr: Data(), exitCode: 0, isTruncated: false)
        }
    }

    static func acceptingPin() -> VaultBinaryPin {
        VaultBinaryPin(
            candidates: ["/pinned/symvault"],
            entryStatus: { _ in .present },
            isExecutable: { _ in true },
            resolveRealPath: { $0 },
            signatureChainValid: { _ in true },
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: true,
                    teamIdentifier: VaultBinaryPin.teamIdentifier,
                    identifier: VaultBinaryPin.toolIdentifier,
                    cdhash: "9f2c0d1c1b7a6e5d4c3b2a190817263544556677"
                )
            }
        )
    }

    // MARK: - Identity and cancellation (real suspended child)

    @Suite(.serialized, .enabled(if: {
        if #available(macOS 27, *) { return true }
        return false
    }(), "Atomic close-on-exec pipes require macOS 27"))
    struct SpawnTests {
        private final class AcceptingValidator: VaultRunningCodeValidating, Sendable {
            func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool { true }
        }
        private final class RefusingValidator: VaultRunningCodeValidating, Sendable {
            func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool { false }
        }

        @Test func aRejectedIdentityStopsTheChildBeforeItsValueOutputIsRead() async throws {
            let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let marker = directory.appendingPathComponent("ran")
            let identity = VaultCodeIdentity(
                path: "/bin/sh", cdhash: "fixture", teamIdentifier: nil,
                identifier: VaultBinaryPin.toolIdentifier
            )
            let binary = VaultPinnedBinary(path: "/bin/sh", requestedPath: "/bin/sh", identity: identity)
            let runner = VaultBoundValueRunner(validator: RefusingValidator())
            do {
                _ = try await runner.run(
                    binary: binary,
                    arguments: ["-c", "printf fixture > \"$1\"; printf fixture", "sh", marker.path],
                    timeout: 5
                )
                Issue.record("a rejected child must not produce a result")
            } catch let error as VaultBindingError {
                #expect(error == .bindingRejected)
                #expect(!error.errorDescription!.contains(VaultValueReleaseTests.canary))
            }
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }

        @Test func cancellingTheValueRequestKillsTheChild() async throws {
            let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let marker = directory.appendingPathComponent("later")
            let spawned = Mutex<pid_t>(0)
            let identity = VaultCodeIdentity(
                path: "/bin/sh", cdhash: "fixture", teamIdentifier: nil,
                identifier: VaultBinaryPin.toolIdentifier
            )
            let binary = VaultPinnedBinary(path: "/bin/sh", requestedPath: "/bin/sh", identity: identity)
            let runner = VaultBoundValueRunner(
                validator: AcceptingValidator(),
                observe: { event in
                    if case .spawned(let pid) = event { spawned.withLock { $0 = pid } }
                }
            )
            let task = Task {
                try await runner.run(
                    binary: binary,
                    arguments: ["-c", "sleep 3; printf value > \(marker.path)"],
                    timeout: 10
                )
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while spawned.withLock({ $0 }) == 0 && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let pid = spawned.withLock { $0 }
            #expect(pid > 0)
            task.cancel()
            _ = try? await task.value
            var status: Int32 = 0
            #expect(waitpid(pid, &status, WNOHANG) == -1)
            #expect(errno == ECHILD) // the runner reaped it
            try await Task.sleep(for: .milliseconds(150))
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }

    // MARK: - View model state

    @MainActor
    @Test func theCanaryNeverAppearsInLoggerOutputOrErrorDescriptions() async {
        let logger = RecordingLogger()
        let canaryError = NSError(
            domain: "vault-fixture", code: 5,
            userInfo: [NSLocalizedDescriptionKey: VaultValueReleaseTests.canary]
        )
        let client = FakeValueClient(.failure(canaryError))
        let vm = await makeViewModel(client: client, logger: logger)
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(vm.visibleValue == nil)
        #expect(!(vm.errorMessage ?? "").contains(VaultValueReleaseTests.canary))
        #expect(!(vm.errorDetail ?? "").contains(VaultValueReleaseTests.canary))
        #expect(logger.messages.allSatisfy { !$0.contains(VaultValueReleaseTests.canary) })
    }

    @MainActor
    @Test func aFailedIdentityCheckDiscardsTheValueAndDisablesTheSurface() async {
        let client = FakeValueClient(.failure(VaultValueError.bindingRejected))
        let vm = await makeViewModel(client: client)
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(vm.visibleValue == nil)
        #expect(vm.valueAccess.blocker == .binaryBindingFailed)
        #expect(vm.valueControlReason(.reveal)?.contains("verified") == true)
        let calls = client.revealCalls
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(client.revealCalls == calls) // disabled: no retry
    }

    @MainActor
    @Test func capabilitiesGateRevealTotpAndCopy() async {
        let client = FakeValueClient(.reveal(Self.revealValue()))
        let handshake = EnabledHandshake(
            capabilities: Set<VaultAccessCapability>([.fields, .reveal, .set, .create]), method: "passphrase_tty"
        )
        let vm = VaultViewModel(
            client: MetadataClient(Self.detail()), handshake: handshake,
            valueClient: client, valueLogger: RecordingLogger()
        )
        await vm.refreshValueAccess()
        #expect(vm.valueControlReason(.reveal)?.contains("passphrase_tty") == true)
        #expect(vm.canUseValue(.totp) == false)
        #expect(vm.canCopyValue == false)
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(client.revealCalls == 0)
        #expect(vm.visibleValue == nil)

        let dialog = EnabledHandshake(
            capabilities: Set<VaultAccessCapability>([.fields, .reveal, .totp, .copy, .set, .create]), method: "touch_id"
        )
        let ready = VaultViewModel(
            client: MetadataClient(Self.detail()), handshake: dialog,
            valueClient: client, valueLogger: RecordingLogger()
        )
        await ready.refreshValueAccess()
        #expect(ready.canUseValue(.reveal))
        #expect(ready.canUseValue(.totp))
        #expect(ready.canCopyValue)
    }

    @MainActor
    @Test func theThirtySecondWindowAndEveryHideTriggerWork() async {
        var now = ContinuousClock.now
        let client = FakeValueClient(.reveal(Self.revealValue()))
        let logger = RecordingLogger()
        let vm = await makeViewModel(client: client, logger: logger, clock: { now })
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(vm.visibleValue?.text == VaultValueReleaseTests.canary)
        now += .seconds(29)
        vm.valueClockDidTick()
        #expect(vm.visibleValue != nil)

        now += .seconds(1)
        vm.valueClockDidTick()
        #expect(vm.visibleValue == nil)
        #expect(logger.messages.contains("value hidden expired"))

        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(vm.visibleValue != nil)
        vm.hideValues(reason: "window_inactive")
        #expect(vm.visibleValue == nil)
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        await vm.lock()
        #expect(vm.visibleValue == nil)
        #expect(logger.messages.contains("value hidden locked"))
    }

    @MainActor
    @Test func totpCountdownNeverRequestsASecondCode() async {
        var now = ContinuousClock.now
        let client = FakeValueClient(.totp(Self.totpValue(remaining: 12)))
        let vm = await makeViewModel(client: client, clock: { now })
        await vm.requestValue(.totp, path: Self.path, field: "totp", version: Self.version)
        #expect(client.totpCalls == 1)
        #expect(vm.remainingSeconds == 12)
        now += .seconds(5)
        vm.valueClockDidTick()
        #expect(vm.remainingSeconds == 7)
        #expect(client.totpCalls == 1)
        now += .seconds(7)
        vm.valueClockDidTick()
        #expect(vm.visibleValue == nil)
        #expect(client.totpCalls == 1)
        await vm.requestValue(.totp, path: Self.path, field: "totp", version: Self.version)
        #expect(client.totpCalls == 2)
    }

    @MainActor
    @Test func cancelClearsTheWaitingStateWithoutShowingAValue() async {
        let client = FakeValueClient(.failure(CancellationError()))
        let vm = await makeViewModel(client: client)
        await vm.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(vm.visibleValue == nil)
        #expect(vm.isAwaitingValue == false)
        #expect(vm.statusMessage == "Vault approval request cancelled.")
    }

    @MainActor
    private func makeViewModel(
        client: FakeValueClient,
        logger: RecordingLogger = RecordingLogger(),
        clock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) async -> VaultViewModel {
        let vm = VaultViewModel(
            client: MetadataClient(Self.detail()), handshake: EnabledHandshake(),
            valueClient: client, valueLogger: logger, valueClock: clock
        )
        vm.availability = .ready
        await vm.refreshValueAccess()
        return vm
    }
}
