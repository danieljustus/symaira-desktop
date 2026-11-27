// VaultAccessHandshake — D1's capability check over the pinned binary.
//
// Design r9 §7.4 D1: `symvault access status --json` with a 5 s timeout, run on
// entering Credentials and after any update. The value surface is enabled only
// when the command exits 0, the document is complete, parses, its
// `schema_version` is known, every required capability is advertised,
// `value_gate` is `required` and an approval method is available. Any other
// answer — including a missing or rejected binary — disables the value features
// for this refresh: no retry and no fallback to `get`.
//
// The answer is used only when the **running child** was bound to the code
// object the pin validated (`VaultBoundStatusRunner`). A binding failure
// discards the output before it is parsed, so no decision is ever made from code
// that was not the signed binary (review B1).
//
// Both the pin and the runner are protocols so every state is unit-testable with
// fakes; production uses `VaultBinaryPin` and `VaultBoundStatusRunner`.

#if os(macOS)
import Foundation
import SymairaCLIRunner

/// The D1 handshake.
public struct VaultAccessHandshake: Sendable {
    /// D1's bound on the capability check.
    public static let statusTimeout: Double = 5

    public let pin: VaultBinaryPin
    public let runner: any VaultPinnedRunning

    public init(
        pin: VaultBinaryPin = VaultBinaryPin(),
        runner: any VaultPinnedRunning = VaultBoundStatusRunner()
    ) {
        self.pin = pin
        self.runner = runner
    }

    /// Runs the handshake and returns the decision, never throwing: a failure
    /// is a disabled value surface with the reason.
    public func perform(profile: String? = nil) async -> VaultValueAccess {
        await perform(profile: profile, statusRead: { _ in })
    }

    public func performWithPresence(profile: String?) async -> (decision: VaultValueAccess, presence: Bool) {
        var presence = false
        let decision = await perform(profile: profile) { presence = $0.presenceConfigured }
        return (decision, presence)
    }

    /// Clipboard recovery needs a bound feature advertisement, not permission
    /// to request a new value or the availability of an approval prompt.
    func supportsClipboardRecoveryToken(target: VaultClipboardTarget) async -> Bool {
        guard target.isValid else { return false }
        var supported = false
        _ = await perform(profile: target.profile, vaultPath: target.vaultPath) { supported = $0.supportsClipboardRecoveryToken }
        return supported
    }

    private func perform(profile: String?, vaultPath: String? = nil, statusRead: (VaultAccessStatus) -> Void) async -> VaultValueAccess {
        let binary: VaultPinnedBinary
        switch pin.resolve() {
        case .missing:
            return .disabled(.binaryMissing)
        case .rejected(_, _, let reason):
            return .disabled(.binaryRejected(reason))
        case .pinned(let found):
            binary = found
        }

        let result: CLIResult
        do {
            result = try await runner.run(
                binary: binary,
                arguments: Self.arguments(profile: profile, vaultPath: vaultPath),
                timeout: Self.statusTimeout
            )
        } catch let error as VaultBindingError {
            switch error {
            case .identityUnavailable, .bindingRejected:
                return .disabled(.binaryBindingFailed)
            case .spawnFailed:
                return .disabled(.binaryUnlaunchable)
            }
        } catch let error as CLIRunnerError {
            switch error {
            case .timeout:
                return .disabled(.statusTimeout)
            case .executionFailed(let code, _):
                return .disabled(.statusFailed(exitCode: code))
            case .outputTruncated:
                return .disabled(.statusTruncated)
            case .binaryNotFound, .invalidJSON, .schemaMismatch:
                return .disabled(.statusFailed(exitCode: -1))
            }
        } catch {
            return .disabled(.statusFailed(exitCode: -1))
        }

        // A cut-off answer is not a document, even when its prefix parses.
        guard !result.isTruncated else {
            return .disabled(.statusTruncated)
        }
        guard result.exitCode == 0 else {
            return .disabled(.statusFailed(exitCode: result.exitCode))
        }

        let status: VaultAccessStatus
        do {
            status = try VaultAccessStatus.parse(result.stdout)
        } catch let error as VaultAccessStatusError {
            switch error {
            case .invalidJSON:
                return .disabled(.statusUnreadable)
            case .unknownSchema(let schema):
                return .disabled(.unknownSchema(schema))
            }
        } catch {
            return .disabled(.statusUnreadable)
        }

        statusRead(status)
        let missing = VaultAccessCapability.required.subtracting(status.capabilities)
        guard missing.isEmpty else {
            return .disabled(.missingCapabilities(missing.sorted { $0.rawValue < $1.rawValue }))
        }
        guard status.valueGate == "required" else {
            return .disabled(.valueGateOff(status.valueGate))
        }
        guard status.approvalAvailable else {
            return .disabled(.approvalUnavailable(status.approvalMethod))
        }
        return .enabled(status)
    }

    /// `--color never` keeps escape codes out of the JSON; a profile selects a
    /// named vault exactly as it does for every other command.
    static func arguments(profile: String?, vaultPath: String? = nil) -> [String] {
        var arguments = ["--color", "never"]
        if let vaultPath { arguments += ["--vault", vaultPath] }
        if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profile.isEmpty {
            arguments += ["--profile", profile]
        }
        return arguments + ["access", "status", "--json"]
    }
}
#endif
