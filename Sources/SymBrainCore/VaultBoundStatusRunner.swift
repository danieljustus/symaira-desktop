// VaultBoundStatusRunner — D1's execution binding for the pinned binary.
//
// Design r9 §7.4 D1 requires that a value control is enabled only from the
// answer of the *pinned* binary. A pathname check alone cannot establish that:
// `SecStaticCodeCheckValidity` validates the file that is on disk at that
// moment, and `exec` resolves the path again, so a replacement between the two
// steps is the code that runs (review B1).
//
// This file closes that gap on macOS:
//
// 1. the pin validates the resolved real path (identifier, Team `M4744F3TAA`,
//    Apple anchor) and keeps the static code identity (`cdhash`) it checked;
// 2. the child is spawned **suspended** (`POSIX_SPAWN_START_SUSPENDED`);
// 3. while it is still suspended, the running process is validated against the
//    same dynamic requirement and its static code identity is compared;
// 4. only then is the child resumed and its unnamed output pipes read. A
//    mismatch kills and reaps it without reading either pipe.
//
// This runner is deliberately limited to **value-free** D1 status. The static
// cdhash check is not a binding to the mapped image; D3 value release must
// close that gap and separately validate its output handling.

#if os(macOS)
import Darwin
import Foundation
import Security
import SymairaCLIRunner

/// What a code check actually validated, in a form that can be compared with
/// the running process' own code identity.
public struct VaultCodeIdentity: Sendable, Equatable {
    /// The resolved real path the static check ran on.
    public let path: String
    /// The code directory hash (`kSecCodeInfoUnique`) of that exact file.
    public let cdhash: String
    public let teamIdentifier: String?
    public let identifier: String

    public init(path: String, cdhash: String, teamIdentifier: String?, identifier: String) {
        self.path = path
        self.cdhash = cdhash
        self.teamIdentifier = teamIdentifier
        self.identifier = identifier
    }
}

/// The one code requirement §4.2.9 defines, used by the static check and by the
/// running-child check so both cannot drift apart.
///
/// The two `certificate` clauses are the Developer ID markers in the HK5
/// artefact's designated requirement (vault decision D, HK0 step 10). They are
/// not decorative: they narrow the accepted signer to a Developer ID-signed
/// build, and are checked by `SecStaticCode`/`SecCode` alike.
public enum VaultCodeRequirement {
    public static func text(identifier: String, team: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\""
    }

    public static func make(identifier: String, team: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(
            text(identifier: identifier, team: team) as CFString, [], &requirement
        )
        guard status == errSecSuccess else { return nil }
        return requirement
    }

    /// Hex form of a `cdhash` value; `nil` when the value is absent or not a
    /// hash.
    static func cdhashString(_ value: Any?) -> String? {
        if let data = value as? Data {
            guard !data.isEmpty else { return nil }
            return data.map { String(format: "%02x", $0) }.joined()
        }
        if let data = value as? NSData {
            return cdhashString(data as Data)
        }
        if let text = value as? String, !text.isEmpty {
            return text.lowercased()
        }
        return nil
    }
}

/// Validates the code object of a **running** process.
public protocol VaultRunningCodeValidating: Sendable {
    /// Returns `true` only when the dynamic requirement and static identity
    /// match. Implementations must not signal, wait for or reap the child.
    func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool
}

/// The production validator: guest code by pid, the pinned requirement, and the
/// static `cdhash`.
public struct SecCodeGuestValidator: VaultRunningCodeValidating {
    public let team: String
    public let identifier: String

    public init(
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier
    ) {
        self.team = team
        self.identifier = identifier
    }

    public func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool {
        guard pid > 0 else { return false }
        var guest: SecCode?
        // The spawn runner exclusively owns wait/reap and holds the PID until
        // validation has decided or been abandoned. It never acts on a late
        // validation result. We have no public, entitlement-free acquisition
        // of this child's audit token for kSecGuestAttributeAudit in this path.
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest else {
            return false
        }
        // 1. The same requirement the static pin used, evaluated against the
        //    code object that is actually mapped in the running process.
        guard let requirement = VaultCodeRequirement.make(identifier: identifier, team: team),
              SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else {
            return false
        }

        // 2. The running process must be the file the pin resolved, not another
        //    Team-signed symvault started from a different location.
        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLength = pathBuffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(raw.count))
        }
        guard pathLength > 0 else { return false }
        let runningPath = String(decoding: pathBuffer.prefix { $0 != 0 }, as: UTF8.self)
        guard Self.normalizedPath(URL(fileURLWithPath: runningPath))
            == Self.normalizedPath(URL(fileURLWithPath: expected.path)) else {
            return false
        }

        // 3. …and that file must still be the build the static check validated.
        //    `SecCodeCopyStaticCode` reads the executable behind the running
        //    process, so a replacement with different code fails here. Residual:
        //    a file swapped back between `exec` and this check compares equal;
        //    requirement check (1) still describes the loaded code.
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess,
              let staticCode,
              let running = Self.identity(of: staticCode) else {
            return false
        }
        return running.cdhash == expected.cdhash
            && running.identifier == expected.identifier
            && running.teamIdentifier == expected.teamIdentifier
    }

    static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The code identity of a `SecStaticCode`.
    static func identity(of code: SecStaticCode) -> VaultCodeIdentity? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess, let info = information as? [String: Any] else {
            return nil
        }
        guard let cdhash = VaultCodeRequirement.cdhashString(info[kSecCodeInfoUnique as String]),
              let identifier = info[kSecCodeInfoIdentifier as String] as? String else {
            return nil
        }
        return VaultCodeIdentity(
            path: "",
            cdhash: cdhash,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
            identifier: identifier
        )
    }
}

/// Why a pinned invocation produced no usable answer.
public enum VaultBindingError: Error, Equatable, Sendable, LocalizedError {
    /// The pin carries no validated code identity, so nothing can be bound.
    case identityUnavailable
    /// The running child is not the code object the pin validated. Its output
    /// was discarded and the child was stopped before it could act.
    case bindingRejected
    /// The child or its status channel could not be set up or collected.
    case spawnFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .identityUnavailable:
            return "The pinned Symaira Vault binary has no verified code identity."
        case .bindingRejected:
            return "The running Symaira Vault process is not the verified binary."
        case .spawnFailed(let code):
            return "The pinned Symaira Vault binary could not be run (errno \(code))."
        }
    }
}

/// Runs value-free commands of the pinned binary under the execution binding.
public protocol VaultPinnedRunning: Sendable {
    func run(
        binary: VaultPinnedBinary,
        arguments: [String],
        timeout: Double
    ) async throws -> CLIResult
}

/// The production runner: spawn suspended, validate the running child, resume,
/// then read the answer.
public struct VaultBoundStatusRunner: VaultPinnedRunning {
    /// A capability document is a few KiB; the bound is only a sanity limit for
    /// an answer this app will reject anyway.
    public static let defaultMaxOutputBytes = 256 * 1024

    public let validator: any VaultRunningCodeValidating
    public let maxOutputBytes: Int

    public init(
        validator: any VaultRunningCodeValidating = SecCodeGuestValidator(),
        maxOutputBytes: Int = VaultBoundStatusRunner.defaultMaxOutputBytes
    ) {
        self.validator = validator
        self.maxOutputBytes = maxOutputBytes
    }

    public func run(
        binary: VaultPinnedBinary,
        arguments: [String],
        timeout: Double
    ) async throws -> CLIResult {
        guard let identity = binary.identity else { throw VaultBindingError.identityUnavailable }
        let validator = self.validator
        return try await VaultSuspendedLaunch.run(
            path: binary.path,
            arguments: arguments,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            validate: { pid in validator.validateRunningChild(pid: pid, expected: identity) }
        )
    }
}
#endif
