// VaultBoundValueRunner — D3's execution binding for value-bearing commands.
//
// D1/D2 bind the *status* child by comparing a static code hash read from the
// file. The D1 review explicitly withheld that residual for value release: a
// same-path file can be swapped back after `exec` while a different build runs.
//
// This runner uses the documented Security framework route instead:
//
// 1. `SecCodeCopyGuestWithAttributes` resolves the **running** guest by PID
//    (the suspended-spawn owner holds the PID unreaped until the decision).
// 2. `SecCodeCheckValidity` applies the §4.2.9 requirement (identifier, Team
//    `M4744F3TAA`, Apple anchor) plus the pinned cdhash to that guest.
// 3. An independent process-path check keeps a same-hash build at an
//    unexpected location outside this boundary. The dynamic check, not this
//    pathname or a copied SecStaticCode, establishes loaded-image identity.

#if os(macOS)
import Darwin
import Foundation
import Security
import SymairaCLIRunner

/// Validates the code object of a running process against the build the pin
/// checked on disk. Values are never read or returned by a validator.
public struct VaultLoadedCodeValidator: VaultRunningCodeValidating {
    public let team: String
    public let identifier: String
    private let requirementForHash: @Sendable (String) -> SecRequirement?

    public init(
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier
    ) {
        self.init(team: team, identifier: identifier) { hash in
            VaultCodeRequirement.make(identifier: identifier, team: team, cdhash: hash)
        }
    }

    init(team: String, identifier: String, requirement: @escaping @Sendable (String) -> SecRequirement?) {
        self.team = team
        self.identifier = identifier
        self.requirementForHash = requirement
    }

    public func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool {
        guard pid > 0, expected.cdhash.count == 40 else { return false }
        var guest: SecCode?
        // The spawn runner exclusively owns wait/reap and keeps this PID
        // unreaped while validation runs. No audit token is available without
        // an entitlement in this child-spawn path, so PID lookup is safe here.
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest else { return false }

        // The §4.2.9 requirement plus the pinned cdhash, evaluated against the
        // guest's dynamic code object, not against a file pathname.
        guard let requirement = requirementForHash(expected.cdhash),
              SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { return false }

        // A different correctly signed symvault started from another location
        // must not release a value even when its cdhash happens to match.
        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = pathBuffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(raw.count))
        }
        guard length > 0 else { return false }
        let runningPath = String(decoding: pathBuffer.prefix { $0 != 0 }, as: UTF8.self)
        return SecCodeGuestValidator.normalizedPath(URL(fileURLWithPath: runningPath))
            == SecCodeGuestValidator.normalizedPath(URL(fileURLWithPath: expected.path))
    }
}

public extension VaultCodeRequirement {
    /// The one §4.2.9 requirement with the pinned cdhash conjoined. The hash
    /// narrows the requirement to the exact build the app validated on disk.
    static func text(identifier: String, team: String, cdhash: String) -> String {
        "\(text(identifier: identifier, team: team)) and cdhash H\"\(cdhash)\""
    }

    static func make(identifier: String, team: String, cdhash: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(
            text(identifier: identifier, team: team, cdhash: cdhash) as CFString, [], &requirement
        )
        guard status == errSecSuccess else { return nil }
        return requirement
    }
}

/// A value-bearing command of the pinned binary, run only after the running
/// process has been bound to the validated code.
public protocol VaultBoundValueRunning: Sendable {
    func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult
    func run(binary: VaultPinnedBinary, arguments: [String], stdin: Data?, timeout: Double) async throws -> CLIResult
}

public extension VaultBoundValueRunning {
    func run(binary: VaultPinnedBinary, arguments: [String], stdin: Data?, timeout: Double) async throws -> CLIResult {
        guard stdin == nil else { throw VaultValueError.launchUnavailable }
        return try await run(binary: binary, arguments: arguments, timeout: timeout)
    }
}

public struct VaultBoundValueRunner: VaultBoundValueRunning {
    /// The CLI's documented approval prompt timeout (`--timeout`, default 60 s).
    /// The app passes it explicitly so its own deadline can be derived from it.
    public static let approvalTimeoutSeconds: Double = 60
    /// Approval timeout plus a 10 s margin for spawn, dynamic-code validation,
    /// resume and pipe draining. The whole span is one monotonic deadline.
    public static let launchDeadlineSeconds: Double = approvalTimeoutSeconds + 10
    /// A single JSON result is small; a larger answer is discarded as truncated.
    public static let maxOutputBytes = 1024 * 1024

    public let validator: any VaultRunningCodeValidating
    private let observe: (@Sendable (VaultSuspendedLaunch.Event) -> Void)?
    private let lifetime: VaultPromptLifetime

    public init(validator: any VaultRunningCodeValidating = VaultLoadedCodeValidator()) {
        self.validator = validator
        self.observe = nil
        self.lifetime = .application
    }

    init(validator: any VaultRunningCodeValidating, lifetime: VaultPromptLifetime = VaultPromptLifetime(),
         observe: @escaping @Sendable (VaultSuspendedLaunch.Event) -> Void) {
        self.validator = validator
        self.observe = observe
        self.lifetime = lifetime
    }

    public func run(
        binary: VaultPinnedBinary,
        arguments: [String],
        timeout: Double = VaultBoundValueRunner.launchDeadlineSeconds
    ) async throws -> CLIResult {
        try await run(binary: binary, arguments: arguments, stdin: nil, timeout: timeout)
    }

    public func run(binary: VaultPinnedBinary, arguments: [String], stdin: Data?, timeout: Double) async throws -> CLIResult {
        guard let identity = binary.identity else { throw VaultBindingError.identityUnavailable }
        let validator = self.validator
        let observe = self.observe
        let result = try await VaultSuspendedLaunch.run(
            path: binary.path,
            arguments: arguments,
            timeout: timeout,
            maxOutputBytes: Self.maxOutputBytes,
            stdin: stdin,
            promptLifetime: lifetime,
            observe: observe ?? { _ in },
            validate: { pid in validator.validateRunningChild(pid: pid, expected: identity) }
        )
        return CLIResult(stdout: result.stdout, stderr: Data(), exitCode: result.exitCode, isTruncated: result.isTruncated)
    }
}
#endif
