import Foundation
import Synchronization
import Testing
import SymairaCLIRunner
@testable import SymBrainCore

/// D1 (design r9 §7.4): the handshake and the binary pin.
///
/// Every state is exercised with a fake process runner and a fake signature
/// probe, so nothing here touches a real vault or a real signed binary.
struct VaultAccessHandshakeTests {

    // MARK: - Fixtures

    /// Records the invocations and answers with a fixed outcome.
    private final class FakeRunner: VaultCommandRunner, Sendable {
        enum Outcome: Sendable {
            case result(stdout: String, exitCode: Int32)
            case failure(CLIRunnerError)
        }

        private struct Recorded: Sendable {
            let arguments: [String]
            let timeout: Double
        }

        private let outcome: Outcome
        private let invocations = Mutex<[Recorded]>([])

        init(_ outcome: Outcome) {
            self.outcome = outcome
        }

        var callCount: Int { invocations.withLock { $0.count } }

        var arguments: [String] { invocations.withLock { $0.first?.arguments ?? [] } }

        var timeout: Double { invocations.withLock { $0.first?.timeout ?? 0 } }

        func run(executable: URL, arguments: [String], timeout: Double) async throws -> CLIResult {
            invocations.withLock { $0.append(Recorded(arguments: arguments, timeout: timeout)) }
            switch outcome {
            case .result(let stdout, let exitCode):
                return CLIResult(
                    stdout: Data(stdout.utf8), stderr: Data(), exitCode: exitCode
                )
            case .failure(let error):
                throw error
            }
        }
    }

    /// A pin that accepts one existing path and reports the pinned identity.
    private static func acceptingPin(
        path: String = "/pinned/symvault",
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier,
        requirementSatisfied: Bool = true,
        chainValid: Bool = true
    ) -> VaultBinaryPin {
        VaultBinaryPin(
            candidates: [path],
            isExecutable: { _ in true },
            resolveRealPath: { _ in "/resolved/symvault" },
            signatureChainValid: { _ in chainValid },
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: requirementSatisfied,
                    teamIdentifier: team,
                    identifier: identifier
                )
            }
        )
    }

    private static func document(
        schema: Int = 1,
        gate: String = "required",
        approval: String = "touch_id",
        capabilities: [String] = VaultAccessCapability.allCases.map(\.rawValue)
    ) -> String {
        let capabilityJSON = capabilities.map { "\"\($0)\":true" }.joined(separator: ",")
        return """
        {"schema_version":\(schema),"value_gate":"\(gate)","approval":"\(approval)",\
        "idle_lock":"none","hardening_state":"unavailable",\
        "capabilities":{\(capabilityJSON)},\
        "keychain":{"hardening":"unavailable","origin":"unknown","passphrase_presence":"absent",\
        "presence_slots":0,"generation":0,"rotation":"none","legacy_pending":0}}
        """
    }

    private static func perform(
        pin: VaultBinaryPin,
        runner: FakeRunner
    ) async -> VaultValueAccess {
        await VaultAccessHandshake(pin: pin, runner: runner).perform(profile: nil)
    }

    // MARK: - The nine D1 states

    @Test func aMissingBinaryDisablesValuesWithoutRunningAnything() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = VaultBinaryPin(candidates: ["/definitely/not/installed/symvault"])
        let access = await Self.perform(pin: pin, runner: runner)

        #expect(access == .disabled(.binaryMissing))
        #expect(!access.isEnabled)
        #expect(runner.callCount == 0)
    }

    @Test func anUnsignedBinaryDisablesValuesWithoutRetryingOrRunningAnything() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = Self.acceptingPin(requirementSatisfied: false)
        let access = await Self.perform(pin: pin, runner: runner)

        #expect(access == .disabled(.binaryRejected(.requirementUnsatisfied)))
        #expect(runner.callCount == 0)
    }

    @Test func aBrokenSignatureChainIsRejectedBeforeTheRequirementProbe() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = Self.acceptingPin(chainValid: false)
        let access = await Self.perform(pin: pin, runner: runner)

        #expect(access == .disabled(.binaryRejected(.requirementUnsatisfied)))
        #expect(runner.callCount == 0)
    }

    @Test func aBinaryFromAnotherTeamIsRejected() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = Self.acceptingPin(team: "OTHERTEAM9")
        let access = await Self.perform(pin: pin, runner: runner)

        #expect(access == .disabled(.binaryRejected(.wrongTeam(actual: "OTHERTEAM9"))))
        #expect(runner.callCount == 0)
        #expect(access.blocker?.reason.contains("OTHERTEAM9") == true)
    }

    @Test func aBinaryWithTheWrongExecutableIdentifierIsRejected() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = Self.acceptingPin(identifier: "com.example.symvault")
        let access = await Self.perform(pin: pin, runner: runner)

        #expect(access == .disabled(.binaryRejected(.wrongIdentifier(actual: "com.example.symvault"))))
        #expect(runner.callCount == 0)
    }

    @Test func aTimedOutStatusCheckDisablesAndIsNotRetried() async {
        let runner = FakeRunner(.failure(.timeout(seconds: 5)))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.statusTimeout))
        #expect(runner.timeout == 5)
        #expect(runner.callCount == 1)
    }

    @Test func aNonZeroStatusExitDisables() async {
        let runner = FakeRunner(.result(stdout: "", exitCode: 5))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.statusFailed(exitCode: 5)))
        #expect(runner.callCount == 1)
    }

    @Test func unreadableJSONDisables() async {
        let runner = FakeRunner(.result(stdout: "not a document", exitCode: 0))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.statusUnreadable))
    }

    @Test func anUnknownSchemaVersionDisables() async {
        let runner = FakeRunner(.result(stdout: Self.document(schema: 2), exitCode: 0))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.unknownSchema(2)))
    }

    @Test func aMissingCapabilityDisablesAndNamesEveryMissingMember() async {
        let runner = FakeRunner(
            .result(stdout: Self.document(capabilities: ["fields", "reveal", "totp", "set"]), exitCode: 0)
        )
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.missingCapabilities([.copy, .create])))
        #expect(access.blocker?.reason.contains("copy, create") == true)
    }

    @Test func aGateThatIsOffDisables() async {
        let runner = FakeRunner(.result(stdout: Self.document(gate: "off"), exitCode: 0))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.valueGateOff("off")))
    }

    @Test func anUnavailableApprovalMethodDisables() async {
        for method in ["none", "unavailable", "passphrase_tty"] {
            let runner = FakeRunner(.result(stdout: Self.document(approval: method), exitCode: 0))
            let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)
            #expect(access == .disabled(.approvalUnavailable(method)), "method \(method)")
        }
    }

    @Test func theApprovalObjectFormIsUnderstood() async {
        let accepted = """
        {"schema_version":1,"value_gate":"required","approval":{"available":true,"method":"touch_id"},\
        "capabilities":{"fields":true,"reveal":true,"copy":true,"totp":true,"set":true,"create":true}}
        """
        let access = await Self.perform(
            pin: Self.acceptingPin(), runner: FakeRunner(.result(stdout: accepted, exitCode: 0))
        )
        #expect(access.isEnabled)

        let refused = """
        {"schema_version":1,"value_gate":"required","approval":{"available":false,"method":"device_password"},\
        "capabilities":{"fields":true,"reveal":true,"copy":true,"totp":true,"set":true,"create":true}}
        """
        let refusedAccess = await Self.perform(
            pin: Self.acceptingPin(), runner: FakeRunner(.result(stdout: refused, exitCode: 0))
        )
        #expect(refusedAccess == .disabled(.approvalUnavailable("device_password")))
    }

    @Test func theCapabilityArrayFormIsUnderstood() async {
        let document = """
        {"schema_version":1,"value_gate":"required","approval":"touch_id",\
        "capabilities":["fields","reveal","copy","totp","set","create"]}
        """
        let access = await Self.perform(
            pin: Self.acceptingPin(), runner: FakeRunner(.result(stdout: document, exitCode: 0))
        )
        #expect(access.isEnabled)
    }

    @Test func aFullyCapableRequiredStatusEnablesTheValueSurface() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access.isEnabled)
        #expect(access.blocker == nil)
        #expect(access.updateHint == nil)
        #expect(access.status?.valueGate == "required")
        #expect(access.status?.capabilities == VaultAccessCapability.required)
        #expect(access.status?.approvalMethod == "touch_id")
        // D1's command and bound.
        #expect(runner.arguments == ["--color", "never", "access", "status", "--json"])
        #expect(runner.timeout == 5)
    }

    @Test func theProfileFlagPrecedesTheAccessGroup() {
        #expect(
            VaultAccessHandshake.arguments(profile: "work")
                == ["--color", "never", "--profile", "work", "access", "status", "--json"]
        )
        #expect(
            VaultAccessHandshake.arguments(profile: "  ")
                == ["--color", "never", "access", "status", "--json"]
        )
    }

    /// ADR 0045 ("What S8 does not close", item 4): today's CLI prints the S4
    /// document — a method string and no capability object. D1 must read that as
    /// "not ready" rather than fail open, and must say what is missing.
    @Test func theShippingStatusDocumentKeepsTheValueSurfaceClosed() async {
        let shipping = """
        {"schema_version":1,"value_gate":"required","approval":"touch_id","idle_lock":"none",\
        "hardening_state":"unavailable","keychain":{"hardening":"unavailable","origin":"unknown",\
        "passphrase_presence":"absent","presence_slots":0,"generation":0,"rotation":"none","legacy_pending":0}}
        """
        let access = await Self.perform(
            pin: Self.acceptingPin(), runner: FakeRunner(.result(stdout: shipping, exitCode: 0))
        )

        #expect(!access.isEnabled)
        guard case .disabled(.missingCapabilities(let missing)) = access else {
            Issue.record("the shipping document must close the value surface")
            return
        }
        #expect(Set(missing) == VaultAccessCapability.required)
        #expect(access.updateHint?.hasPrefix("Update Symaira Vault") == true)
    }
}

// MARK: - The pin itself

struct VaultBinaryPinTests {
    private static func pin(
        candidates: [String],
        existing: Set<String>,
        chainValid: Bool = true,
        probe: @escaping @Sendable (String) -> VaultPinProbe = { _ in
            VaultPinProbe(
                requirementSatisfied: true,
                teamIdentifier: VaultBinaryPin.teamIdentifier,
                identifier: VaultBinaryPin.toolIdentifier
            )
        }
    ) -> VaultBinaryPin {
        VaultBinaryPin(
            candidates: candidates,
            isExecutable: { existing.contains($0) },
            resolveRealPath: { "real:" + $0 },
            signatureChainValid: { _ in chainValid },
            probe: probe
        )
    }

    @Test func thePinnedListStartsWithTheWrapperAndHasNoPATHEntry() {
        #expect(VaultBinaryPin.pinnedCandidates.first == VaultBinaryPin.wrapperBinaryPath)
        #expect(VaultBinaryPin.pinnedCandidates.contains("/opt/homebrew/bin/symvault"))
        #expect(VaultBinaryPin.pinnedCandidates.allSatisfy { $0.hasPrefix("/") })
        #expect(VaultBinaryPin.teamIdentifier == "M4744F3TAA")
        #expect(VaultBinaryPin.toolIdentifier == "symvault")
    }

    @Test func theRequirementIsCheckedOnTheResolvedRealPath() {
        let pin = Self.pin(
            candidates: ["/opt/homebrew/bin/symvault"],
            existing: ["/opt/homebrew/bin/symvault"]
        )
        guard case .pinned(let binary) = pin.resolve() else {
            Issue.record("expected the pinned binary")
            return
        }
        #expect(binary.requestedPath == "/opt/homebrew/bin/symvault")
        #expect(binary.path == "real:/opt/homebrew/bin/symvault")
    }

    @Test func theFirstExistingCandidateDecidesWithoutFallingThrough() {
        let pin = Self.pin(
            candidates: ["/wrapper/symvault", "/opt/homebrew/bin/symvault"],
            existing: ["/wrapper/symvault", "/opt/homebrew/bin/symvault"],
            probe: { _ in
                VaultPinProbe(requirementSatisfied: false, teamIdentifier: nil, identifier: nil)
            }
        )
        guard case .rejected(let requested, _, let reason) = pin.resolve() else {
            Issue.record("expected a refusal")
            return
        }
        #expect(requested == "/wrapper/symvault")
        #expect(reason == .requirementUnsatisfied)
    }

    @Test func anAbsentCandidateFallsThroughToTheNextPinnedPath() {
        let pin = Self.pin(
            candidates: ["/wrapper/symvault", "/opt/homebrew/bin/symvault"],
            existing: ["/opt/homebrew/bin/symvault"]
        )
        guard case .pinned(let binary) = pin.resolve() else {
            Issue.record("expected the Homebrew binary")
            return
        }
        #expect(binary.requestedPath == "/opt/homebrew/bin/symvault")
    }

    @Test func noCandidateAtAllIsMissing() {
        let pin = Self.pin(candidates: ["/a", "/b"], existing: [])
        #expect(pin.resolve() == .missing)
    }
}
