// VaultAccessStatus — the D1 handshake document of `symvault access`.
//
// Design r9 §7.4 D1: on entering Credentials and after any update the app runs
// `symvault access status --json` and offers a value control only when the
// document is readable, its schema is known, it advertises every capability
// the value surface needs, the gate is `required` and an approval method is
// available. Anything else keeps list, path search, delete and import working
// and hides the value controls — there is no fallback to `get`.
//
// `approval` is a method **string** — `touch_id`, `device_password`,
// `passphrase_tty`, `none` or `unavailable` (§6.3, §6.6). A value can only be
// released through an OS dialog, so `passphrase_tty`, `none`, `unavailable` and
// every unknown string mean "no approval available". An interim object form is
// still decoded, but only a recognised method string together with an explicit
// `available: true` can admit it — no method, an unknown method or a
// non-Boolean `available` all close the gate.
//
// The `capabilities` object is what the CLI now emits; a capability that is
// absent, `false` or unreadable counts as not offered. Nothing here reads a
// value.

#if os(macOS)
import CoreFoundation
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
    public var presenceConfigured: Bool = false
    /// Additive transport support, independent of approval and value capability.
    public var supportsClipboardRecoveryToken: Bool = false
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

        let (method, available) = Self.approval(from: root["approval"])
        let keychain = root["keychain"] as? [String: Any]
        let slots = keychain?["presence_slots"] as? NSNumber
        let presenceConfigured = keychain?["passphrase_presence"] as? String == "migrated"
            && slots.map { CFGetTypeID($0) != CFBooleanGetTypeID() && [1, 2].contains($0.doubleValue) } == true
        return VaultAccessStatus(
            schemaVersion: schema,
            valueGate: valueGate,
            approvalMethod: method,
            approvalAvailable: available,
            capabilities: capabilities(from: root["capabilities"]),
            hardeningState: root["hardening_state"] as? String,
            presenceConfigured: presenceConfigured,
            supportsClipboardRecoveryToken: (root["features"] as? [String])?.contains("clipboard_recovery_token") == true
        )
    }

    /// Decodes `approval` (§6.3, §6.6).
    ///
    /// The document emits a method string. Only the two OS-dialog methods
    /// (`touch_id`, `device_password`) can approve a value for Desktop;
    /// `passphrase_tty` "does not count for MCP or Desktop", and `none`,
    /// `unavailable` and every unknown string cannot approve anything.
    ///
    /// The interim object form requires **both** a recognised method string and
    /// an explicit `available: true`. A missing method, an unknown or
    /// non-dialog method and a non-Boolean `available` are all unavailable, so
    /// the object form can never admit `none`, TTY or an unknown method.
    static func approval(from raw: Any?) -> (method: String, available: Bool) {
        switch raw {
        case let text as String:
            return (text, valueApprovalMethods.contains(text))
        case let object as [String: Any]:
            guard let method = object["method"] as? String else {
                return ("unavailable", false)
            }
            return (method, isJSONTrue(object["available"]) && valueApprovalMethods.contains(method))
        default:
            return ("unavailable", false)
        }
    }

    /// JSONSerialization represents booleans and numbers as NSNumber; Swift's
    /// Bool cast alone also admits numeric 1 on Darwin.
    private static func isJSONTrue(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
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
    /// The first candidate that exists is not an executable regular file.
    /// §7.4 D1: only a genuinely absent candidate may advance to the next
    /// pinned path, so this refuses instead of falling through.
    case notExecutable
    /// A filesystem error prevented the first candidate from being inspected.
    case pathUnreadable
    /// The code identity (`cdhash`) of the candidate could not be read, so the
    /// running process could not be bound to what was validated.
    case identityUnreadable
    case wrongTeam(actual: String?)
    case wrongIdentifier(actual: String?)

    /// A code-only sentence: never a value, never a path.
    public var reason: String {
        switch self {
        case .requirementUnsatisfied:
            return "its code signature does not satisfy the pinned requirement"
        case .notExecutable:
            return "it is present but not an executable file"
        case .pathUnreadable:
            return "its filesystem entry could not be inspected"
        case .identityUnreadable:
            return "its code identity could not be read"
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
    /// The running child could not be bound to the code object the pin
    /// validated, so its output was discarded (D1 provenance boundary).
    case binaryBindingFailed
    /// The pinned binary exists and passed the pin but could not be started.
    case binaryUnlaunchable
    case statusTimeout
    case statusFailed(exitCode: Int32)
    case statusUnreadable
    /// The answer was cut off by the output limit; a parseable prefix is not a
    /// complete document.
    case statusTruncated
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
        case .binaryBindingFailed:
            return "The running Symaira Vault process could not be verified as the signed binary, so its answer was discarded."
        case .binaryUnlaunchable:
            return "Symaira Vault could not be started from its pinned location."
        case .statusTimeout:
            return "Symaira Vault did not answer the capability check in time."
        case .statusFailed(let exitCode):
            return "Symaira Vault refused the capability check (exit \(exitCode))."
        case .statusUnreadable:
            return "Symaira Vault answered with a capability document this app cannot read."
        case .statusTruncated:
            return "Symaira Vault answered with a capability document that was cut off."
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
///
/// `.checking` is the conservative state while a handshake is in flight: an
/// unknown answer is never an enabled surface, so a stale decision cannot keep
/// a value control alive across a revalidation.
public enum VaultValueAccess: Sendable, Equatable {
    case checking
    case enabled(VaultAccessStatus)
    case disabled(VaultValueAccessBlocker)

    public var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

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
