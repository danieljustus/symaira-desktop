// VaultValueRelease — D3's value-bearing `symvault access` calls.
//
// A revealed value or TOTP code exists only as a Swift value returned to the
// view model for one short display window. It is never encoded, logged, put in
// an error description, indexed, sent to the palette/AI context or written to a
// pasteboard by this slice (design §7.4 D3/D5). CLI output is parsed in place;
// the JSON bytes are zeroed before the function returns and no stdout/stderr
// text is kept on any error path. Failures carry codes only.

#if os(macOS)
import Foundation
import OSLog
import SymairaCLIRunner

/// Explicit operations that can release one value, either to the display or to Vault's clipboard.
public enum VaultValueOperation: String, Sendable, Equatable {
    case reveal
    case totp
    case copy

    public var capability: VaultAccessCapability {
        switch self {
        case .reveal: return .reveal
        case .totp: return .totp
        case .copy: return .copy
        }
    }
}

/// One released value, held in memory for the display window only.
/// Deliberately not `Codable` and not `CustomStringConvertible`: there is no
/// serialization or diagnostic rendering path for a secret.
public struct VaultReleasedValue: Sendable, Equatable {
    public let operation: VaultValueOperation
    public let path: String
    public let field: String
    public let version: String
    public let text: String
    /// TOTP only: the CLI's period and remaining seconds at generation time.
    public let period: Int?
    public let remaining: Int?

    public init(
        operation: VaultValueOperation,
        path: String,
        field: String,
        version: String,
        text: String,
        period: Int? = nil,
        remaining: Int? = nil
    ) {
        self.operation = operation
        self.path = path
        self.field = field
        self.version = version
        self.text = text
        self.period = period
        self.remaining = remaining
    }
}

/// A value failure. Every case is a code or a bounded class of failure; none
/// can carry stdout, stderr, a value, a length or a digest (design §7.4 D5).
public enum VaultValueError: Error, Equatable, Sendable, LocalizedError {
    case bindingRejected
    case launchUnavailable
    case launchFailed(Int32)
    case timeout
    case outputTruncated
    case invalidResponse
    case staleVersion
    /// A CLI refusal: the `error.code` from the JSON envelope and its exit code.
    case cli(code: String, exitCode: Int32)

    /// A code-only reason suitable for a UI caption, logger event or test.
    public var code: String {
        switch self {
        case .bindingRejected: return "binding_rejected"
        case .launchUnavailable: return "launch_unavailable"
        case .launchFailed(let value): return "launch_failed_\(value)"
        case .timeout: return "approval_timeout"
        case .outputTruncated: return "output_truncated"
        case .invalidResponse: return "invalid_response"
        case .staleVersion: return "entry_changed"
        case .cli(let code, _): return code
        }
    }

    public var errorDescription: String? {
        switch self {
        case .cli(let code, let exitCode):
            return "Symaira Vault refused the request (\(code), exit \(exitCode))."
        default:
            return "Symaira Vault could not release the value (\(code))."
        }
    }
}

/// The value surface used by the view model. Fakes implement this protocol.
public protocol VaultValueOperating: Sendable {
    func reveal(path: String, field: String, version: String, profile: String?) async throws -> VaultReleasedValue
    func totp(path: String, version: String, profile: String?) async throws -> VaultReleasedValue
}

public struct VaultValueClient: VaultValueOperating {
    public static let totpField = "totp"
    public let pin: VaultBinaryPin
    public let runner: any VaultBoundValueRunning

    public init(pin: VaultBinaryPin = VaultBinaryPin(), runner: any VaultBoundValueRunning = VaultBoundValueRunner()) {
        self.pin = pin
        self.runner = runner
    }

    public func reveal(
        path: String, field: String, version: String, profile: String?
    ) async throws -> VaultReleasedValue {
        guard Self.validPath(path), Self.validField(field), Self.validVersion(version) else {
            throw VaultValueError.invalidResponse
        }
        let command = ["access", "reveal", path, "--field", field, "--expect-version", version,
                       "--timeout", "\(Int(VaultBoundValueRunner.approvalTimeoutSeconds))s", "--json"]
        let result = try await run(command: command, profile: profile)
        return try Self.parse(
            result, operation: .reveal, expectedPath: path, expectedField: field, expectedVersion: version
        )
    }

    public func totp(path: String, version: String, profile: String?) async throws -> VaultReleasedValue {
        guard Self.validPath(path), Self.validVersion(version) else { throw VaultValueError.invalidResponse }
        let command = ["access", "totp", path, "--expect-version", version,
                       "--timeout", "\(Int(VaultBoundValueRunner.approvalTimeoutSeconds))s", "--json"]
        let result = try await run(command: command, profile: profile)
        return try Self.parse(
            result, operation: .totp, expectedPath: path, expectedField: Self.totpField, expectedVersion: version
        )
    }

    func run(command: [String], profile: String?, stdin: Data? = nil, vaultPath: String? = nil,
             timeout: Double = VaultBoundValueRunner.launchDeadlineSeconds) async throws -> CLIResult {
        let binary: VaultPinnedBinary
        switch pin.resolve() {
        case .pinned(let found): binary = found
        case .missing: throw VaultValueError.launchUnavailable
        case .rejected: throw VaultValueError.bindingRejected
        }
        var arguments = ["--color", "never"]
        if let vaultPath { arguments += ["--vault", vaultPath] }
        if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty {
            arguments += ["--profile", profile]
        }
        arguments += command
        do {
            let result = try await runner.run(
                binary: binary, arguments: arguments, stdin: stdin, timeout: timeout
            )
            guard !result.isTruncated else { throw VaultValueError.outputTruncated }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VaultValueError {
            throw error
        } catch let error as VaultBindingError {
            switch error {
            case .identityUnavailable, .bindingRejected: throw VaultValueError.bindingRejected
            case .spawnFailed(let code): throw code == ENOTSUP ? VaultValueError.launchUnavailable : VaultValueError.launchFailed(code)
            }
        } catch let error as CLIRunnerError {
            switch error {
            case .timeout: throw VaultValueError.timeout
            case .outputTruncated: throw VaultValueError.outputTruncated
            default: throw VaultValueError.invalidResponse
            }
        } catch {
            throw VaultValueError.invalidResponse
        }
    }

    /// Parses one JSON result without retaining the raw bytes. A refusal is a
    /// code-only error built from `error.code`; stderr is never read.
    static func parse(
        _ result: CLIResult,
        operation: VaultValueOperation,
        expectedPath: String,
        expectedField: String,
        expectedVersion: String
    ) throws -> VaultReleasedValue {
        var data = result.stdout
        defer { data.resetBytes(in: 0..<data.count) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if result.exitCode == 0 { throw VaultValueError.invalidResponse }
            throw refusal(from: data, exitCode: result.exitCode)
        }
        if result.exitCode != 0 { throw refusal(from: data, exitCode: result.exitCode) }
        guard let schema = object["schema_version"] as? Int, schema == 1,
              object["path"] as? String == expectedPath,
              object["field"] as? String == expectedField,
              object["version"] as? String == expectedVersion else {
            throw VaultValueError.invalidResponse
        }

        switch operation {
        case .reveal:
            guard let text = object["value"] as? String, !text.isEmpty else {
                throw VaultValueError.invalidResponse
            }
            return VaultReleasedValue(
                operation: .reveal, path: expectedPath, field: expectedField,
                version: expectedVersion, text: text
            )
        case .copy:
            throw VaultValueError.invalidResponse // Copy has a separate receipt, never plaintext.
        case .totp:
            guard let code = object["code"] as? String, Self.validCode(code),
                  let period = object["period"] as? Int, (1...300).contains(period),
                  let remaining = object["remaining"] as? Int, (1...period).contains(remaining) else {
                throw VaultValueError.invalidResponse
            }
            return VaultReleasedValue(
                operation: .totp, path: expectedPath, field: expectedField,
                version: expectedVersion, text: code, period: period, remaining: remaining
            )
        }
    }

    static func refusal(from data: Data, exitCode: Int32) -> VaultValueError {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let raw = error["code"] as? String else {
            return .cli(code: "unknown_error", exitCode: exitCode)
        }
        return .cli(code: safeCode(raw), exitCode: exitCode)
    }

    // A string that merely resembles a code may actually be a secret. Only the
    // protocol's known literals can enter UI/diagnostics; never echo CLI prose.
    static func safeCode(_ raw: String) -> String {
        let known: Set<String> = [
            "approval_busy", "approval_denied", "approval_timeout", "approval_unavailable",
            "approval_cancelled", "rate_limited", "approval_rate_limited", "entry_changed",
            "entry_exists", "entry_not_found", "field_not_found", "field_not_scalar", "field_not_revealable",
            "required_field", "invalid_value", "locked", "audit_unavailable", "config_invalid",
            "config_changed", "config_migration_conflict", "migration_failed", "not_initialized",
            "pasteboard_unavailable", "clipboard_not_ours", "clipboard_clear_failed", "copy_not_found", "recovery_token_reused",
            "write_failed", "read_failed", "open_failed", "unlock_failed", "keychain_hardening_unavailable",
            "hardening_migration_required", "rotation_in_progress", "unknown_error"
        ]
        return known.contains(raw) ? raw : "unknown_error"
    }

    static func validPath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("-"), !path.hasPrefix("/"), !path.hasSuffix("/"),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func validField(_ field: String) -> Bool {
        !field.isEmpty && !field.contains("/") && !field.contains("\0")
            && !field.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    }

    private static func validVersion(_ version: String) -> Bool {
        !version.isEmpty && version.count <= 128
            && version.unicodeScalars.allSatisfy {
                let v = $0.value
                return (v >= 97 && v <= 102) || (v >= 65 && v <= 70) || (v >= 48 && v <= 57)
            }
    }

    private static func validCode(_ code: String) -> Bool {
        code.count >= 3 && code.count <= 10
            && code.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }
}

// MARK: - Value-safe events

/// A log event can carry an operation name, a code or a hide reason — never a
/// value. The production logger is `os.Logger`; tests inject a recorder.
public enum VaultValueEvent: Sendable, Equatable {
    case requested(String)
    case released(String)
    case failed(String)
    case hidden(String)
    case disabled(String)

    public var message: String {
        switch self {
        case .requested(let operation): return "value request \(operation)"
        case .released(let operation): return "value released \(operation)"
        case .failed(let code): return "value failed \(code)"
        case .hidden(let reason): return "value hidden \(reason)"
        case .disabled(let reason): return "value surface disabled \(reason)"
        }
    }
}

public protocol VaultValueLogging: Sendable {
    func record(_ event: VaultValueEvent)
}

public struct OSLogVaultValueLogger: VaultValueLogging {
    private let logger = Logger(subsystem: "com.symaira.brain", category: "vault-values")

    public init() {}

    public func record(_ event: VaultValueEvent) {
        logger.notice("\(event.message, privacy: .public)")
    }
}
#endif
