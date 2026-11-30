import Darwin
import Foundation
import Security
import Synchronization
import Testing
import SymairaCLIRunner
@testable import SymBrainCore
@testable import SymairaToolKit

/// D1 (design r9 §7.4): the handshake, the binary pin and the execution binding.
///
/// Every state is exercised with a fake runner and a fake signature probe, so
/// nothing here touches a real vault or a real signed binary.
struct VaultAccessHandshakeTests {

    // MARK: - Fixtures

    /// Records the invocations and answers with a fixed outcome.
    private final class FakeRunner: VaultPinnedRunning, Sendable {
        enum Outcome: Sendable {
            case result(stdout: String, exitCode: Int32, isTruncated: Bool = false)
            case failure(any Error)
        }

        private struct Recorded: Sendable {
            let path: String
            let cdhash: String?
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

        var binaryPath: String? { invocations.withLock { $0.first?.path } }

        var binaryCDHash: String? { invocations.withLock { $0.first?.cdhash } }

        func run(
            binary: VaultPinnedBinary,
            arguments: [String],
            timeout: Double
        ) async throws -> CLIResult {
            invocations.withLock {
                $0.append(
                    Recorded(
                        path: binary.path,
                        cdhash: binary.identity?.cdhash,
                        arguments: arguments,
                        timeout: timeout
                    )
                )
            }
            switch outcome {
            case .result(let stdout, let exitCode, let isTruncated):
                return CLIResult(
                    stdout: Data(stdout.utf8),
                    stderr: Data(),
                    exitCode: exitCode,
                    isTruncated: isTruncated
                )
            case .failure(let error):
                throw error
            }
        }
    }

    static let fixtureCDHash = "9f2c0d1c1b7a6e5d4c3b2a190817263544556677"

    /// A pin that accepts one existing path and reports the pinned identity.
    private static func acceptingPin(
        path: String = "/pinned/symvault",
        resolvedPath: String = "/resolved/symvault",
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier,
        requirementSatisfied: Bool = true,
        chainValid: Bool = true,
        cdhash: String? = fixtureCDHash
    ) -> VaultBinaryPin {
        VaultBinaryPin(
            candidates: [path],
            entryStatus: { _ in .present },
            isExecutable: { _ in true },
            resolveRealPath: { _ in resolvedPath },
            signatureChainValid: { _ in chainValid },
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: requirementSatisfied,
                    teamIdentifier: team,
                    identifier: identifier,
                    cdhash: cdhash
                )
            }
        )
    }

    private static func document(
        schema: Int = 1,
        gate: String = "required",
        approval: String = "touch_id",
        approvalJSON: String? = nil,
        capabilities: [String] = VaultAccessCapability.allCases.map(\.rawValue)
    ) -> String {
        let capabilityJSON = capabilities.map { "\"\($0)\":true" }.joined(separator: ",")
        let approvalField = approvalJSON ?? "\"\(approval)\""
        return """
        {"schema_version":\(schema),"value_gate":"\(gate)","approval":\(approvalField),\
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

    /// The exact document the CLI now emits (`v1/s8b-capabilities`): a method
    /// string, and a capability object whose members can be `false`.
    static let realCapabilitiesDocument = """
    {"schema_version":1,"value_gate":"required","approval":"unavailable",\
    "idle_lock":"none","hardening_state":"unavailable",\
    "capabilities":{"fields":true,"reveal":true,"copy":false,"totp":true,"set":false,"create":false},\
    "keychain":{"hardening":"unavailable","origin":"unknown","passphrase_presence":"absent",\
    "presence_slots":0,"generation":0,"rotation":"none","legacy_pending":0}}
    """

    // MARK: - The D1 states

    @Test func aMissingBinaryDisablesValuesWithoutRunningAnything() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let pin = VaultBinaryPin(
            candidates: ["/definitely/not/installed/symvault"],
            entryStatus: { _ in .absent }
        )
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

    /// B1: a candidate whose code identity cannot be read has nothing to bind a
    /// running child to, so it is refused rather than accepted on the pathname.
    @Test func aCandidateWithoutACodeIdentityIsRejected() async {
        let runner = FakeRunner(.result(stdout: Self.document(), exitCode: 0))
        let access = await Self.perform(pin: Self.acceptingPin(cdhash: nil), runner: runner)

        #expect(access == .disabled(.binaryRejected(.identityUnreadable)))
        #expect(runner.callCount == 0)
    }

    @Test func aTimedOutStatusCheckDisablesAndIsNotRetried() async {
        let runner = FakeRunner(.failure(CLIRunnerError.timeout(seconds: 5)))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.statusTimeout))
        #expect(runner.timeout == 5)
        #expect(runner.callCount == 1)
    }

    /// B1: the runner refuses to hand over the answer when the running child is
    /// not the validated code object. The output must be discarded.
    @Test func aBindingFailureDiscardsTheStatusAnswerAndDisables() async {
        let runner = FakeRunner(.failure(VaultBindingError.bindingRejected))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.binaryBindingFailed))
        #expect(access.status == nil)
        #expect(access.updateHint?.contains("could not be verified") == true)
        #expect(runner.callCount == 1)
    }

    @Test func aChildThatCannotBeStartedDisablesWithoutAnAnswer() async {
        let runner = FakeRunner(.failure(VaultBindingError.spawnFailed(13)))
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.binaryUnlaunchable))
        #expect(runner.callCount == 1)
    }

    /// B6: a truncated answer is not a document, even when the prefix parses.
    @Test func aTruncatedStatusAnswerDisables() async {
        let runner = FakeRunner(
            .result(stdout: Self.document(), exitCode: 0, isTruncated: true)
        )
        let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)

        #expect(access == .disabled(.statusTruncated))
        #expect(runner.callCount == 1)
    }

    private struct ShellFixture: VaultPinnedRunning {
        let command: String
        var parameters: [String] = []
        var cap = VaultBoundStatusRunner.defaultMaxOutputBytes
        var environment: [String: String] = [:]
        var observe: @Sendable (VaultSuspendedLaunch.Event) -> Void = { _ in }

        func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult {
            try await VaultSuspendedLaunch.run(
                path: binary.path, arguments: ["-c", command, "fixture"] + parameters,
                timeout: timeout, maxOutputBytes: cap, parentEnvironment: environment,
                observe: observe, validate: { _ in true }
            )
        }
    }

    @available(macOS 27.0, *)
    @Test func onlyTheValidatedChildPipeCanSupplyTheStatusAnswer() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("bound-no-entry-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let forged = Self.document()
        let disabled = Self.document(gate: "off")
        let attemptedWrite = directory.appendingPathComponent("symvault-bound.forged")
        let seen = Mutex<[String]>([])
        let fixture = ShellFixture(
            command: #"if [ "${SYMVAULT_CONFIG+x}" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; printf '%s' "$2" >&2"#,
            parameters: [disabled, forged], environment: [
                "TMPDIR": directory.path, "SYMVAULT_CONFIG": "fixture-untrusted-config"
            ],
            observe: { event in
                switch event {
                case .channelsReady(let out, let err):
                    // At the deterministic pre-spawn point, both write ends
                    // already exist. No name can be opened in the temp dir.
                    #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == [])
                    for fd in [out, err] {
                        var metadata = stat()
                        #expect(fstat(fd, &metadata) == 0)
                        #expect((metadata.st_mode & S_IFMT) == S_IFIFO)
                        #expect(metadata.st_nlink == 0)
                        #expect(fcntl(fd, F_GETFD) == FD_CLOEXEC)
                    }
                    let opened = open(attemptedWrite.path, O_WRONLY | O_NOFOLLOW)
                    let error = errno
                    #expect(opened == -1 && error == ENOENT)
                    if opened >= 0 { close(opened) }
                    seen.withLock { $0.append("no entry") }
                case .reaped:
                    #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == [])
                    // Simulate a same-UID write after child exit, before the
                    // runner returns its capture to the handshake.
                    do { try Data(forged.utf8).write(to: attemptedWrite) }
                    catch { Issue.record("could not plant test decoy: \(error)") }
                    seen.withLock { $0.append("post-exit decoy") }
                default:
                    break
                }
            }
        )
        let pin = Self.acceptingPin(resolvedPath: "/bin/sh")
        let access = await VaultAccessHandshake(pin: pin, runner: fixture).perform()
        #expect(access == .disabled(.valueGateOff("off")))
        #expect(seen.withLock { $0 } == ["no entry", "post-exit decoy"])
        #expect(try Data(contentsOf: attemptedWrite) == Data(forged.utf8))

        let positive = ShellFixture(command: fixture.command, parameters: [forged, disabled])
        let accepted = await VaultAccessHandshake(pin: pin, runner: positive).perform()
        #expect(accepted.isEnabled)
    }

    @available(macOS 27.0, *)
    @Test(arguments: [true, false])
    func realTruncatedOutputCannotEnableAParseableStatus(useStderr: Bool) async {
        let answer = Self.document()
        let command = #"printf '%s' "$1"; printf '%8192s' ' '"# + (useStderr ? " >&2" : "")
        let fixture = ShellFixture(command: command, parameters: [answer], cap: answer.utf8.count)
        let pin = Self.acceptingPin(resolvedPath: "/bin/sh")
        let access = await VaultAccessHandshake(pin: pin, runner: fixture).perform()
        #expect(access == .disabled(.statusTruncated))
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

    /// §6.3: only the two OS-dialog methods can release a value for Desktop.
    @Test func anUnavailableApprovalMethodDisables() async {
        for method in ["none", "unavailable", "passphrase_tty", "osascript", ""] {
            let runner = FakeRunner(.result(stdout: Self.document(approval: method), exitCode: 0))
            let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)
            #expect(access == .disabled(.approvalUnavailable(method)), "method \(method)")
        }
        for method in ["touch_id", "device_password"] {
            let runner = FakeRunner(.result(stdout: Self.document(approval: method), exitCode: 0))
            let access = await Self.perform(pin: Self.acceptingPin(), runner: runner)
            #expect(access.isEnabled, "method \(method)")
        }
    }

    /// B2: the object form requires a recognised method **and** an explicit
    /// `available: true`; it can never admit `none`, TTY or an unknown method.
    @Test func theApprovalObjectFormRequiresAKnownMethodAndExplicitAvailability() async {
        let refused: [String] = [
            #"{"available":true,"method":"none"}"#,
            #"{"available":true,"method":"passphrase_tty"}"#,
            #"{"available":true,"method":"unavailable"}"#,
            #"{"available":true,"method":"osascript"}"#,
            #"{"available":true,"method":"TOUCH_ID"}"#,
            #"{"available":true}"#,
            #"{"available":"true","method":"touch_id"}"#,
            #"{"method":"touch_id"}"#,
            #"{"available":false,"method":"device_password"}"#,
        ]
        for approval in refused {
            let access = await Self.perform(
                pin: Self.acceptingPin(),
                runner: FakeRunner(
                    .result(stdout: Self.document(approvalJSON: approval), exitCode: 0)
                )
            )
            #expect(!access.isEnabled, "approval \(approval) must not enable values")
        }

        for approval in [#"{"available":true,"method":"touch_id"}"#,
                         #"{"available":true,"method":"device_password"}"#] {
            let access = await Self.perform(
                pin: Self.acceptingPin(),
                runner: FakeRunner(
                    .result(stdout: Self.document(approvalJSON: approval), exitCode: 0)
                )
            )
            #expect(access.isEnabled, "approval \(approval) must enable values")
        }
    }

    @Test func numericApprovalAvailabilityCannotEnableValues() async {
        let answer = Self.document(approvalJSON: #"{"available":1,"method":"touch_id"}"#)
        let access = await Self.perform(pin: Self.acceptingPin(), runner: FakeRunner(.result(stdout: answer, exitCode: 0)))
        #expect(access == .disabled(.approvalUnavailable("touch_id")))
    }

    @Test func aCapabilitySetToFalseCountsAsNotOffered() async {
        let access = await Self.perform(
            pin: Self.acceptingPin(),
            runner: FakeRunner(.result(stdout: Self.realCapabilitiesDocument, exitCode: 0))
        )
        #expect(access == .disabled(.missingCapabilities([.copy, .create, .set])))
    }

    /// The exact document `symvault access status --json` emits on
    /// `v1/s8b-capabilities` (coordinator fact, 2026-11-25).
    @Test func theEmittedCapabilitiesDocumentIsDecodedWithoutGuessing() throws {
        let status = try VaultAccessStatus.parse(Data(Self.realCapabilitiesDocument.utf8))
        #expect(status.schemaVersion == 1)
        #expect(status.valueGate == "required")
        #expect(status.approvalMethod == "unavailable")
        #expect(status.approvalAvailable == false)
        #expect(status.capabilities == [.fields, .reveal, .totp])
        #expect(status.hardeningState == "unavailable")
    }

    /// A document without an `approval` member fails closed instead of erroring
    /// open, and a non-string/non-object value is unavailable too.
    @Test func aDocumentWithoutAnApprovalMemberCannotEnableValues() throws {
        let withoutApproval = """
        {"schema_version":1,"value_gate":"required",\
        "capabilities":{"fields":true,"reveal":true,"copy":true,"totp":true,"set":true,"create":true}}
        """
        let status = try VaultAccessStatus.parse(Data(withoutApproval.utf8))
        #expect(status.approvalAvailable == false)
        #expect(status.approvalMethod == "unavailable")

        let numeric = """
        {"schema_version":1,"value_gate":"required","approval":7,\
        "capabilities":{"fields":true,"reveal":true,"copy":true,"totp":true,"set":true,"create":true}}
        """
        #expect(try VaultAccessStatus.parse(Data(numeric.utf8)).approvalAvailable == false)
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
        // B1: the runner receives the binary the pin validated, including the
        // code identity the running child has to match.
        #expect(runner.binaryPath == "/resolved/symvault")
        #expect(runner.binaryCDHash == Self.fixtureCDHash)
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

    /// ADR 0045 ("What S8 does not close", item 4): the S4 document has no
    /// capability object. D1 must read that as "not ready" rather than fail
    /// open, and must say what is missing.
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
        executable: Set<String>? = nil,
        chainValid: Bool = true,
        cdhash: String? = VaultAccessHandshakeTests.fixtureCDHash,
        probe: @escaping @Sendable (String) -> VaultPinProbe = { _ in
            VaultPinProbe(
                requirementSatisfied: true,
                teamIdentifier: VaultBinaryPin.teamIdentifier,
                identifier: VaultBinaryPin.toolIdentifier,
                cdhash: VaultAccessHandshakeTests.fixtureCDHash
            )
        }
    ) -> VaultBinaryPin {
        VaultBinaryPin(
            candidates: candidates,
            entryStatus: { existing.contains($0) ? .present : .absent },
            isExecutable: { (executable ?? existing).contains($0) },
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
        #expect(VaultBinaryPin.toolIdentifier == "com.symaira.symvault")
    }

    /// symvault <= 0.25.0 (the old Homebrew formula) reports the bare
    /// `symvault` identifier. Even a probe that claims the requirement passed
    /// must not let that binary through: the pin is the only identity gate.
    @Test func theOldHomebrewIdentifierIsRejectedWithoutFallingThrough() {
        let pin = Self.pin(
            candidates: ["/opt/homebrew/bin/symvault", "/usr/local/bin/symvault"],
            existing: ["/opt/homebrew/bin/symvault", "/usr/local/bin/symvault"],
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: true,
                    teamIdentifier: VaultBinaryPin.teamIdentifier,
                    identifier: "symvault",
                    cdhash: VaultAccessHandshakeTests.fixtureCDHash
                )
            }
        )
        guard case .rejected(let requested, let real, let reason) = pin.resolve() else {
            Issue.record("the old Homebrew identifier must be rejected, not accepted")
            return
        }
        #expect(requested == "/opt/homebrew/bin/symvault")
        #expect(real == "real:/opt/homebrew/bin/symvault")
        #expect(reason == .wrongIdentifier(actual: "symvault"))
    }

    /// The Developer ID marker OIDs are part of the production requirement, so
    /// a binary without them reports `requirementSatisfied: false` even when
    /// its team and identifier strings happen to match. Refuse it before the
    /// identifier comparison and never look at the next pinned path.
    @Test func aBinaryMissingTheDeveloperIDMarkersIsRejected() {
        let requirement = VaultCodeRequirement.text(
            identifier: VaultBinaryPin.toolIdentifier,
            team: VaultBinaryPin.teamIdentifier
        )
        #expect(requirement.contains("certificate 1[field.1.2.840.113635.100.6.2.6] exists"))
        #expect(requirement.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))

        let pin = Self.pin(
            candidates: ["/Applications/Symaira Vault.app/Contents/MacOS/symvault", "/opt/homebrew/bin/symvault"],
            existing: ["/Applications/Symaira Vault.app/Contents/MacOS/symvault", "/opt/homebrew/bin/symvault"],
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: false,
                    teamIdentifier: VaultBinaryPin.teamIdentifier,
                    identifier: VaultBinaryPin.toolIdentifier,
                    cdhash: VaultAccessHandshakeTests.fixtureCDHash
                )
            }
        )
        guard case .rejected(let requested, _, let reason) = pin.resolve() else {
            Issue.record("a binary without the Developer ID markers must be rejected")
            return
        }
        #expect(requested == "/Applications/Symaira Vault.app/Contents/MacOS/symvault")
        #expect(reason == .requirementUnsatisfied)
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
        #expect(binary.identity?.path == "real:/opt/homebrew/bin/symvault")
        #expect(binary.identity?.cdhash == VaultAccessHandshakeTests.fixtureCDHash)
        #expect(binary.identity?.teamIdentifier == VaultBinaryPin.teamIdentifier)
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

    /// B5: a present but non-executable wrapper must not silently fall through
    /// to the Homebrew binary behind it.
    @Test func aNonExecutableCandidateRefusesInsteadOfFallingThrough() {
        let pin = Self.pin(
            candidates: ["/wrapper/symvault", "/opt/homebrew/bin/symvault"],
            existing: ["/wrapper/symvault", "/opt/homebrew/bin/symvault"],
            executable: ["/opt/homebrew/bin/symvault"]
        )
        guard case .rejected(let requested, _, let reason) = pin.resolve() else {
            Issue.record("a stripped wrapper must refuse, not fall through")
            return
        }
        #expect(requested == "/wrapper/symvault")
        #expect(reason == .notExecutable)
        #expect(reason.reason.contains("not an executable file"))
    }

    /// A wrong file type at the pinned path (a directory) refuses as well.
    @Test func aDirectoryAtThePinnedPathRefuses() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("symvault-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pin = VaultBinaryPin(
            candidates: [directory.path, "/opt/homebrew/bin/symvault"],
            signatureChainValid: { _ in true },
            probe: { _ in
                VaultPinProbe(
                    requirementSatisfied: true,
                    teamIdentifier: VaultBinaryPin.teamIdentifier,
                    identifier: VaultBinaryPin.toolIdentifier,
                    cdhash: VaultAccessHandshakeTests.fixtureCDHash
                )
            }
        )
        guard case .rejected(let requested, _, let reason) = pin.resolve() else {
            Issue.record("a directory must refuse")
            return
        }
        #expect(requested == directory.path)
        #expect(reason == .notExecutable)
    }

    @Test func aBrokenWrapperSymlinkRefusesWithoutProbingHomebrew() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("pin-broken-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let wrapper = directory.appendingPathComponent("symvault")
        try fm.createSymbolicLink(at: wrapper, withDestinationURL: directory.appendingPathComponent("missing"))
        let probed = Mutex<[String]>([])
        let pin = VaultBinaryPin(
            candidates: [wrapper.path, "/opt/homebrew/bin/symvault"],
            entryStatus: { path in
                probed.withLock { $0.append(path) }
                return VaultBinaryPin.defaultEntryStatus(path)
            },
            signatureChainValid: { _ in
                Issue.record("a broken wrapper must not reach signature verification")
                return false
            }
        )
        guard case .rejected(let requested, _, .notExecutable) = pin.resolve() else {
            Issue.record("a broken symlink is not an absent candidate")
            return
        }
        #expect(requested == wrapper.path)
        #expect(probed.withLock { $0 } == [wrapper.path])
    }

    @Test func aRealStatErrorRefusesWithoutProbingHomebrew() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("pin-loop-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let loop = directory.appendingPathComponent("loop")
        try fm.createSymbolicLink(at: loop, withDestinationURL: loop)
        let wrapper = loop.appendingPathComponent("symvault").path
        let probed = Mutex<[String]>([])
        let pin = VaultBinaryPin(
            candidates: [wrapper, "/opt/homebrew/bin/symvault"],
            entryStatus: { path in
                probed.withLock { $0.append(path) }
                return VaultBinaryPin.defaultEntryStatus(path)
            }
        )
        #expect(pin.resolve() == .rejected(requestedPath: wrapper, realPath: wrapper, reason: .pathUnreadable))
        #expect(probed.withLock { $0 } == [wrapper])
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

    /// A temp stand-in for `/Applications/Symaira Vault.app/Contents/MacOS`.
    /// The production pin passes that directory to `BinaryLocator` as an
    /// extra directory; this fixture exercises the same code path without ever
    /// reading the real /Applications tree or codesigning a foreign binary.
    private struct WrapperDirectoryFixture {
        let root: URL
        let directory: URL
        let binary: URL

        init(groupAndWorldWritable: Bool = false) throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(
                "vault-wrapper-\(UUID().uuidString)", isDirectory: true
            )
            let directory = root
                .appendingPathComponent("Symaira Vault.app", isDirectory: true)
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if groupAndWorldWritable {
                try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
            }
            let binary = directory.appendingPathComponent("symvault")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            self.root = root
            self.directory = directory
            self.binary = binary
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    /// D-F4-M4: `VaultBinaryPin.defaultSignatureChainValid` hands the wrapper's
    /// MacOS directory to `BinaryLocator` as an extra directory. A secure
    /// directory must pass the strict provenance check with the injected
    /// verifier, so the wrapper is not silently unresolvable on a real install.
    @Test func wrapperMacOSDirectoryPassesBinaryLocatorStrictCheck() throws {
        let fixture = try WrapperDirectoryFixture()
        defer { fixture.cleanup() }
        let calls = Mutex<[String]>([])
        let locator = BinaryLocator(
            bundle: nil,
            userOverride: nil,
            searchPATH: "",
            extraDirectories: [fixture.directory.path],
            signatureVerifier: { url in
                calls.withLock { $0.append(url.path) }
                return true
            }
        )
        let located = locator.locate("symvault", allowUnverified: false)
        #expect(located?.url.path == fixture.binary.path)
        #expect(located?.source == .extraDirectory)
        #expect(located?.verified == true)
        #expect(calls.withLock { $0 } == [fixture.binary.path])
    }

    /// Negative control: the directory rule really is applied before the
    /// signature verifier runs, so an insecure wrapper directory is refused.
    @Test func aWritableWrapperDirectoryFailsBinaryLocatorStrictCheck() throws {
        let fixture = try WrapperDirectoryFixture(groupAndWorldWritable: true)
        defer { fixture.cleanup() }
        let calls = Mutex<[String]>([])
        let locator = BinaryLocator(
            bundle: nil,
            userOverride: nil,
            searchPATH: "",
            extraDirectories: [fixture.directory.path],
            signatureVerifier: { url in
                calls.withLock { $0.append(url.path) }
                return true
            }
        )
        let located = locator.locate("symvault", allowUnverified: false)
        #expect(located == nil)
        #expect(calls.withLock { $0 }.isEmpty)
    }
}

// MARK: - The real HK5 artefact (static check only, no execution)

/// Verifies the *production* code requirement against the real signed CLI.
/// `SecStaticCodeCreateWithPath` + `SecStaticCodeCheckValidity` only inspect
/// bytes on disk: the artefact is never launched and no macOS dialog is opened.
/// CI machines without the evidence volume skip with an explicit reason.
struct VaultHK5RequirementTests {
    private static let artefactPath = "/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/v1/hk5/run-20261129/Symaira Vault.app/Contents/MacOS/symvault"

    @Test func productionRequirementCarriesTheDeveloperIDMarkers() {
        let text = VaultCodeRequirement.text(
            identifier: VaultBinaryPin.toolIdentifier,
            team: VaultBinaryPin.teamIdentifier
        )
        #expect(text.contains("identifier \"com.symaira.symvault\""))
        #expect(text.contains("anchor apple generic"))
        #expect(text.contains("certificate 1[field.1.2.840.113635.100.6.2.6] exists"))
        #expect(text.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))
        #expect(text.contains("certificate leaf[subject.OU] = \"M4744F3TAA\""))
    }

    @Test(.disabled(
        if: !FileManager.default.fileExists(atPath: VaultHK5RequirementTests.artefactPath),
        "HK5 signed artefact absent at \(VaultHK5RequirementTests.artefactPath); static signature check skipped"
    )) func hk5SignedCLISatisfiesTheProductionRequirement() throws {
        guard let requirement = VaultCodeRequirement.make(
            identifier: VaultBinaryPin.toolIdentifier,
            team: VaultBinaryPin.teamIdentifier
        ) else {
            Issue.record("production requirement did not parse")
            return
        }
        var staticCode: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(
            URL(fileURLWithPath: Self.artefactPath) as CFURL, [], &staticCode
        )
        #expect(created == errSecSuccess)
        guard let staticCode else { return }

        let validated = SecStaticCodeCheckValidity(
            staticCode,
            SecCSFlags(rawValue: kSecCSCheckAllArchitectures),
            requirement
        )
        #expect(validated == errSecSuccess)

        var signingInfo: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo
        )
        #expect(infoStatus == errSecSuccess)
        let info = signingInfo as? [String: Any]
        #expect(info?[kSecCodeInfoIdentifier as String] as? String == VaultBinaryPin.toolIdentifier)
        #expect(info?[kSecCodeInfoTeamIdentifier as String] as? String == VaultBinaryPin.teamIdentifier)
    }
}
