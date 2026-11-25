// VaultAccessStatus — the D1 handshake document of `symvault access`.
//
// Design r9 §7.4 D1: on entering Credentials and after any update the app runs
// `symvault access status --json` and offers a value control only when the
// document is readable, its schema is known, it advertises every capability
// the value surface needs, the gate is `required` and an approval method is
// available. Anything else keeps list, path search, delete and import working
// and hides the value controls — there is no fallback to `get`.
//
// The shipping CLI (ADR 0045, "What S8 does not close" item 4) prints the S4
// document: `approval` is a method *string* and there is no `capabilities`
// object yet. The parser accepts both spellings so the consumer is ready when
// the CLI adds the object, and the gate stays closed against today's binary
// because the required capabilities are absent. Nothing here reads a value.

#if os(macOS)
import Foundation

/// One capability `symvault access status` must advertise before the app
/// offers a value operation (design §7.4 D1, §6.1).
public enum VaultAccessCapability: String, CaseIterable, Sendable, Hashable {
    case fields
    case reveal
    case copy
    case totp
    case set
    case create

    /// The complete set D1 requires. A document that omits any member keeps
    /// every value control hidden.
    public static let required: Set<VaultAccessCapability> = Set(allCases)
}

/// Parsed `symvault access status --json` (design §6.6).
public struct VaultAccessStatus: Sendable, Equatable {
    /// Schema versions this consumer understands.
    public static let supportedSchemaVersions: Set<Int> = [1]

    /// Approval methods that can release a value on this Mac. `passphrase_tty`
    /// is the direct-CLI method and "does not count for MCP or Desktop"
    /// (§6.3); `none`/`unavailable` cannot approve anything.
    public static let valueApprovalMethods: Set<String> = ["touch_id", "device_password"]

    public let schemaVersion: Int
    /// The effective gate state: `required` or `off`.
    public let valueGate: String
    /// `touch_id`, `device_password`, `passphrase_tty`, `none`, `unavailable`
    /// or the object form's `method`.
    public let approvalMethod: String
    /// Whether an approval can be presented right now.
    public let approvalAvailable: Bool
    public let capabilities: Set<VaultAccessCapability>
    /// The §4.4.6 hardening state name; informational, never a gate.
    public let hardeningState: String?
}

/// Why a status document could not be read at all.
public enum VaultAccessStatusError: Error, Equatable, Sendable {
    case invalidJSON
    case unknownSchema(Int)
}

public extension VaultAccessStatus {
    /// Parses `access status --json`, tolerating both the S4 spelling (a
    /// method string, no capability object) and the D1 spelling (an
    /// `approval` object with `available`, a `capabilities` object or array).
    static func parse(_ data: Data) throws -> VaultAccessStatus {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw VaultAccessStatusError.invalidJSON
        }
        guard let schema = root["schema_version"] as? Int else {
            throw VaultAccessStatusError.invalidJSON
        }
        guard supportedSchemaVersions.contains(schema) else {
            throw VaultAccessStatusError.unknownSchema(schema)
        }
        guard let valueGate = root["value_gate"] as? String else {
            throw VaultAccessStatusError.invalidJSON
        }

        let (method, available): (String, Bool)
        switch root["approval"] {
        case let text as String:
            method = text
            available = valueApprovalMethods.contains(text)
        case let object as [String: Any]:
            method = object["method"] as? String
                ?? (object["available"] as? Bool == true ? "unknown" : "unavailable")
            available = object["available"] as? Bool
                ?? valueApprovalMethods.contains(method)
        case nil:
            // §6.6 makes `approval` a required member of the document.
            throw VaultAccessStatusError.invalidJSON
        default:
            throw VaultAccessStatusError.invalidJSON
        }

        return VaultAccessStatus(
            schemaVersion: schema,
            valueGate: valueGate,
            approvalMethod: method,
            approvalAvailable: available,
            capabilities: capabilities(from: root["capabilities"]),
            hardeningState: root["hardening_state"] as? String
        )
    }

    /// Reads a capability object (`{"fields": true, …}`) or the array form
    /// (`["fields", "reveal"]`). A missing or unreadable member is absent, which
    /// closes the gate instead of guessing.
    private static func capabilities(from raw: Any?) -> Set<VaultAccessCapability> {
        switch raw {
        case let object as [String: Any]:
            return Set(object.compactMap { key, value in
                guard (value as? Bool) == true else { return nil }
                return VaultAccessCapability(rawValue: key)
            })
        case let array as [String]:
            return Set(array.compactMap(VaultAccessCapability.init(rawValue:)))
        default:
            return []
        }
    }
}

/// Why the pinned binary was refused (design §4.2.9, §7.4 D1).
public enum VaultBinaryRejection: Equatable, Sendable {
    /// The signature chain is invalid or does not satisfy the pinned
    /// requirement.
    case requirementUnsatisfied
    case wrongTeam(actual: String?)
    case wrongIdentifier(actual: String?)

    /// A code-only sentence: never a value, never a path.
    public var reason: String {
        switch self {
        case .requirementUnsatisfied:
            return "its code signature does not satisfy the pinned requirement"
        case .wrongTeam(let actual):
            return "it was signed by team \(actual ?? "unknown") instead of the Symaira team"
        case .wrongIdentifier(let actual):
            return "its code identifier is \(actual ?? "missing") instead of the one Symaira Vault ships"
        }
    }
}

/// Why a value control is unavailable. Every case is a permanent decision for
/// this refresh — the app never retries and never falls back to `get`.
public enum VaultValueAccessBlocker: Equatable, Sendable {
    case binaryMissing
    case binaryRejected(VaultBinaryRejection)
    case statusTimeout
    case statusFailed(exitCode: Int32)
    case statusUnreadable
    case unknownSchema(Int)
    case missingCapabilities([VaultAccessCapability])
    case valueGateOff(String)
    case approvalUnavailable(String)

    /// The sentence shown beside the "Update Symaira Vault" hint. Codes only —
    /// no value, no length, no digest.
    public var reason: String {
        switch self {
        case .binaryMissing:
            return "Symaira Vault is not installed."
        case .binaryRejected(let rejection):
            return "The installed symvault binary was not accepted: \(rejection.reason)."
        case .statusTimeout:
            return "Symaira Vault did not answer the capability check in time."
        case .statusFailed(let exitCode):
            return "Symaira Vault refused the capability check (exit \(exitCode))."
        case .statusUnreadable:
            return "Symaira Vault answered with a capability document this app cannot read."
        case .unknownSchema(let schema):
            return "Symaira Vault answered with schema \(schema); this app understands schema 1."
        case .missingCapabilities(let missing):
            let names = missing.map(\.rawValue).sorted().joined(separator: ", ")
            return "Symaira Vault does not offer the value surface this app needs (\(names))."
        case .valueGateOff(let state):
            return "Value approval is \(state) in the vault configuration."
        case .approvalUnavailable(let method):
            return "This Mac cannot present an approval (\(method))."
        }
    }
}

/// The D1 outcome: either the value surface is usable, or it is not and the
/// reason names what has to change.
public enum VaultValueAccess: Sendable, Equatable {
    case enabled(VaultAccessStatus)
    case disabled(VaultValueAccessBlocker)

    public var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    public var status: VaultAccessStatus? {
        if case .enabled(let status) = self { return status }
        return nil
    }

    public var blocker: VaultValueAccessBlocker? {
        if case .disabled(let blocker) = self { return blocker }
        return nil
    }

    /// The hint the D1 requirement names, or `nil` while the surface is usable.
    public var updateHint: String? {
        blocker.map { "Update Symaira Vault — \($0.reason)" }
    }
}
#endif
