// VaultAccessHandshake — D1's capability check over the pinned binary.
//
// Design r9 §7.4 D1: `symvault access status --json` with a 5 s timeout, run on
// entering Credentials and after any update. The value surface is enabled only
// when the command exits 0, the document parses, its `schema_version` is known,
// every required capability is advertised, `value_gate` is `required` and an
// approval method is available. Any other answer — including a missing or
// rejected binary — disables the value features for this refresh: no retry and
// no fallback to `get`.
//
// The command runner is a protocol so every state is unit-testable with a fake
// process; production uses SymairaToolKit's `CLIRunner`.

#if os(macOS)
import Foundation
import SymairaCLIRunner

/// One CLI invocation, as far as the handshake and the client need it.
public protocol VaultCommandRunner: Sendable {
    func run(executable: URL, arguments: [String], timeout: Double) async throws -> CLIResult
}

/// The production runner: the shared, exact-pinned `CLIRunner`.
public struct VaultCLIRunner: VaultCommandRunner {
    public let runner: CLIRunner

    public init(runner: CLIRunner = CLIRunner()) {
        self.runner = runner
    }

    public func run(executable: URL, arguments: [String], timeout: Double) async throws -> CLIResult {
        try await runner.run(executable, arguments: arguments, timeout: timeout)
    }
}

/// The D1 handshake.
public struct VaultAccessHandshake: Sendable {
    /// D1's bound on the capability check.
    public static let statusTimeout: Double = 5

    public let pin: VaultBinaryPin
    public let runner: any VaultCommandRunner

    public init(
        pin: VaultBinaryPin = VaultBinaryPin(),
        runner: any VaultCommandRunner = VaultCLIRunner()
    ) {
        self.pin = pin
        self.runner = runner
    }

    /// Runs the handshake and returns the decision, never throwing: a failure
    /// is a disabled value surface with the reason.
    public func perform(profile: String? = nil) async -> VaultValueAccess {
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
                executable: binary.url,
                arguments: Self.arguments(profile: profile),
                timeout: Self.statusTimeout
            )
        } catch let error as CLIRunnerError {
            switch error {
            case .timeout:
                return .disabled(.statusTimeout)
            case .executionFailed(let code, _):
                return .disabled(.statusFailed(exitCode: code))
            case .outputTruncated:
                return .disabled(.statusUnreadable)
            case .binaryNotFound, .invalidJSON, .schemaMismatch:
                return .disabled(.statusFailed(exitCode: -1))
            }
        } catch {
            return .disabled(.statusFailed(exitCode: -1))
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
    static func arguments(profile: String?) -> [String] {
        var arguments = ["--color", "never"]
        if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profile.isEmpty {
            arguments += ["--profile", profile]
        }
        return arguments + ["access", "status", "--json"]
    }
}
#endif
