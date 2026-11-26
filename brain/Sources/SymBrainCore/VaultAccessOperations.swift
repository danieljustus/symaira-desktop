#if os(macOS)
import Foundation
import SymairaCLIRunner

/// No clipboard contents or process identifiers are returned to the app.
public struct VaultCopyReceipt: Sendable, Equatable, Decodable {
    public let copyID: String
    public let expiresAt: Date
    public let clearerStarted: Bool
}

public struct VaultWriteReceipt: Sendable, Equatable {
    public let path: String
    public let field: String?
    public let version: String
    public let fieldCount: Int
}

public protocol VaultAccessWriting: Sendable {
    func set(path: String, field: String, version: String, value: String, profile: String?) async throws -> VaultWriteReceipt
    func clear(path: String, field: String, version: String, profile: String?) async throws -> VaultWriteReceipt
    func create(path: String, values: [String: String], profile: String?) async throws -> VaultWriteReceipt
}

public enum VaultClipboardRecoveryOutcome: Sendable, Equatable {
    case cleared, notOurs, notFound
}

/// Explicit vault selection takes precedence over mutable profile mappings.
public struct VaultClipboardTarget: Codable, Hashable, Sendable {
    let vaultPath: String
    let profile: String?

    init(vaultPath: String, profile: String?) {
        self.vaultPath = vaultPath
        self.profile = profile
    }

    var isValid: Bool {
        vaultPath.hasPrefix("/") && !vaultPath.contains("\0") && !vaultPath.contains("\u{FFFD}")
            && !(profile?.contains("\0") ?? false)
    }
}

public protocol VaultClipboardOperating: Sendable {
    func resolveClipboardTarget(profile: String?) async throws -> VaultClipboardTarget
    func copy(path: String, field: String, version: String, target: VaultClipboardTarget, recoveryToken: String?) async throws -> VaultCopyReceipt
    func clipboardClear(copyID: String, target: VaultClipboardTarget) async throws -> Bool
    func clipboardClear(recoveryToken: String, target: VaultClipboardTarget) async throws -> VaultClipboardRecoveryOutcome
}

public protocol VaultPresenceUnlocking: Sendable {
    func unlockPresence(ttl: String, profile: String?) async throws
}

extension VaultValueClient: VaultClipboardOperating, VaultAccessWriting, VaultPresenceUnlocking {
    /// Resolve with Vault itself, using the same fixed environment and loaded
    /// code validation as copy. Do not recreate its XDG/profile rules in Swift.
    public func resolveClipboardTarget(profile rawProfile: String?) async throws -> VaultClipboardTarget {
        let profile = rawProfile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if let profile, !profile.isEmpty {
            // `doctor` can fall back if a requested profile is invalid. The
            // profile-aware, non-fixing config validation refuses instead.
            let result = try await run(command: ["config", "validate", "--json"], profile: profile,
                                       timeout: VaultAccessHandshake.statusTimeout)
            let config = try Self.decode(result, as: TargetConfigWire.self) { wire in
                guard result.exitCode == 0, wire.valid, wire.path.hasPrefix("/"),
                      (wire.path as NSString).lastPathComponent == "config.yaml" else {
                    throw VaultValueError.invalidResponse
                }
                return wire.path
            }
            path = (config as NSString).deletingLastPathComponent
        } else {
            // With neither profile nor overrides (the bound runner supplies no
            // inherited selection variables), doctor reports the same default
            // `resolve_vault` selects; no explicit-profile fallback is possible.
            let result = try await run(command: ["doctor", "--quick", "--no-network", "--only", "vault.initialized", "--json"],
                                       profile: nil, timeout: VaultAccessHandshake.statusTimeout)
            path = try Self.decode(result, as: TargetDoctorWire.self) { wire in
                guard result.exitCode == 0, wire.schema == "1.0",
                      wire.results.contains(where: { $0.id == "vault.initialized" && $0.status == "ok" }) else {
                    throw VaultValueError.invalidResponse
                }
                return wire.vaultDirectory
            }
        }
        let selected = VaultClipboardTarget(vaultPath: path, profile: profile)
        guard selected.isValid else { throw VaultValueError.invalidResponse }
        // Do not carry symlink aliases that can be retargeted after dispatch.
        let resolved = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        return VaultClipboardTarget(vaultPath: resolved, profile: profile.flatMap { $0.isEmpty ? nil : $0 })
    }

    public func copy(path: String, field: String, version: String, target: VaultClipboardTarget,
                     recoveryToken: String?) async throws -> VaultCopyReceipt {
        try Self.checkTarget(path: path, field: field, version: version)
        guard target.isValid else { throw VaultValueError.invalidResponse }
        var command = ["access", "copy", path, "--field", field, "--expect-version", version, "--ttl", "\(Self.copyTTLSeconds)s",
                       "--timeout", "\(Int(VaultBoundValueRunner.approvalTimeoutSeconds))s"]
        if let recoveryToken {
            guard Self.validRecoveryToken(recoveryToken) else { throw VaultValueError.invalidResponse }
            command += ["--recovery-token", recoveryToken]
        }
        let result = try await run(command: command + ["--json"], profile: target.profile, vaultPath: target.vaultPath)
        return try Self.decode(result, as: CopyWire.self) { wire in
            guard result.exitCode == 0, wire.schema == 1, wire.path == path, wire.field == field,
                  wire.version == version, wire.ttl == Self.copyTTLSeconds, Self.validCopyID(wire.copyID), wire.expiresAt > 0,
                  wire.expiresAt <= 253402300799 else { throw VaultValueError.invalidResponse }
            return VaultCopyReceipt(copyID: wire.copyID, expiresAt: Date(timeIntervalSince1970: Double(wire.expiresAt)),
                                    clearerStarted: wire.clearer)
        }
    }

    static let copyTTLSeconds = 30

    public func clipboardClear(copyID: String, target: VaultClipboardTarget) async throws -> Bool {
        guard Self.validCopyID(copyID), target.isValid else { throw VaultValueError.invalidResponse }
        let result = try await run(command: ["access", "clipboard-clear", "--copy-id", copyID, "--json"],
                                   profile: target.profile, vaultPath: target.vaultPath)
        return try Self.clearOutcome(result, expectedID: copyID) == .cleared
    }

    public func clipboardClear(recoveryToken: String, target: VaultClipboardTarget) async throws -> VaultClipboardRecoveryOutcome {
        guard Self.validRecoveryToken(recoveryToken), target.isValid else { throw VaultValueError.invalidResponse }
        let result = try await run(command: ["access", "clipboard-clear", "--recovery-token", recoveryToken, "--json"],
                                   profile: target.profile, vaultPath: target.vaultPath)
        if result.exitCode == 2 {
            // A malformed response or unknown schema must not discard the only
            // handle for an interrupted copy. Never retain CLI prose.
            var data = result.stdout
            defer { data.resetBytes(in: 0..<data.count) }
            if let wire = try? JSONDecoder().decode(ClearErrorWire.self, from: data),
               wire.schema == 1, wire.error.code == "copy_not_found", wire.error.exitCode == result.exitCode {
                return .notFound
            }
        }
        return try Self.clearOutcome(result, expectedID: nil)
    }

    private static func clearOutcome(_ result: CLIResult, expectedID: String?) throws -> VaultClipboardRecoveryOutcome {
        try decode(result, as: ClearWire.self) { wire in
            guard wire.schema == 1, validCopyID(wire.copyID), expectedID.map({ $0 == wire.copyID }) != false,
                  (wire.cleared ? result.exitCode == 0 && wire.code == nil
                                : result.exitCode == 1 && wire.code == "clipboard_not_ours") else {
                throw VaultValueError.invalidResponse
            }
            return wire.cleared ? .cleared : .notOurs
        }
    }

    public func set(path: String, field: String, version: String, value: String, profile: String?) async throws -> VaultWriteReceipt {
        try Self.checkTarget(path: path, field: field, version: version)
        guard Self.validInputValue(value) else { throw VaultValueError.cli(code: "invalid_value", exitCode: 9) }
        // The CLI strips one shell line terminator. Add our own to preserve a
        // trailing LF/CRLF (and CR immediately before it) in the actual value.
        var input = Data(value.utf8)
        input.append(contentsOf: [13, 10])
        defer { input.resetBytes(in: 0..<input.count) }
        let result = try await run(command: ["access", "set", path, "--field", field,
                                             "--expect-version", version, "--json"], profile: profile, stdin: input)
        return try Self.writeReceipt(result, path: path, field: field)
    }

    public func clear(path: String, field: String, version: String, profile: String?) async throws -> VaultWriteReceipt {
        try Self.checkTarget(path: path, field: field, version: version)
        let result = try await run(command: ["access", "set", path, "--field", field, "--clear",
                                             "--expect-version", version, "--json"], profile: profile)
        return try Self.writeReceipt(result, path: path, field: field)
    }

    public func create(path: String, values: [String: String], profile: String?) async throws -> VaultWriteReceipt {
        guard Self.validPath(path), !values.isEmpty,
              values.allSatisfy({ Self.validField($0.key) && Self.validInputValue($0.value) }) else {
            throw VaultValueError.cli(code: "invalid_value", exitCode: 9)
        }
        // An omitted --type means custom. Field values, including username or
        // URL, belong in this document, not in any metadata flag or argument.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard var input = try? encoder.encode(values) else { throw VaultValueError.invalidResponse }
        defer { input.resetBytes(in: 0..<input.count) }
        guard input.count <= 64 * 1024 else { throw VaultValueError.cli(code: "invalid_value", exitCode: 9) }
        let result = try await run(command: ["access", "create", path, "--json"], profile: profile, stdin: input)
        return try Self.writeReceipt(result, path: path, field: nil)
    }

    public func unlockPresence(ttl: String, profile: String?) async throws {
        guard ["5m", "15m", "1h", "8h"].contains(ttl) else { throw VaultValueError.invalidResponse }
        let result = try await run(command: ["unlock", "--ttl", ttl, "--no-pipe-warning"], profile: profile)
        guard result.exitCode == 0 else { throw VaultValueError.cli(code: "unlock_failed", exitCode: result.exitCode) }
    }

    static func validCopyID(_ id: String) -> Bool { hexToken(id) }
    static func validRecoveryToken(_ token: String) -> Bool { hexToken(token, digits: 32) }

    private static func hexToken(_ token: String, digits: Int = 16) -> Bool {
        token.utf8.count == digits && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func validInputValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && !value.utf8.contains(0)
    }

    private static func checkTarget(path: String, field: String, version: String) throws {
        guard validPath(path), validField(field), hexToken(version) else {
            throw VaultValueError.cli(code: "invalid_value", exitCode: 9)
        }
    }

    private static func writeReceipt(_ result: CLIResult, path: String, field: String?) throws -> VaultWriteReceipt {
        try decode(result, as: WriteWire.self) { wire in
            guard wire.schema == 1, wire.path == path, wire.field == field, hexToken(wire.version), wire.fieldCount >= 0 else {
                throw VaultValueError.invalidResponse
            }
            if result.exitCode == 1, !wire.verified { throw VaultValueError.cli(code: "write_failed", exitCode: 1) }
            guard result.exitCode == 0, wire.ok, wire.verified else { throw VaultValueError.invalidResponse }
            return VaultWriteReceipt(path: path, field: field, version: wire.version, fieldCount: wire.fieldCount)
        }
    }

    private static func decode<Wire: Decodable, Output>(
        _ result: CLIResult, as _: Wire.Type, validate: (Wire) throws -> Output
    ) throws -> Output {
        var data = result.stdout
        defer { data.resetBytes(in: 0..<data.count) }
        // Decoding errors (and arbitrary stdout/stderr) must not leave this boundary.
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else {
            if result.exitCode != 0 { throw refusal(from: data, exitCode: result.exitCode) }
            throw VaultValueError.invalidResponse
        }
        return try validate(wire)
    }

    private struct TargetConfigWire: Decodable {
        let path: String, valid: Bool
    }

    private struct TargetDoctorWire: Decodable {
        struct Check: Decodable { let id: String, status: String }
        let schema: String, vaultDirectory: String, results: [Check]
        enum CodingKeys: String, CodingKey { case schema = "schema_version", vaultDirectory = "vault_dir", results }
    }

    private struct CopyWire: Decodable {
        let schema: Int, path: String, field: String, version: String, copyID: String
        let ttl: Int, expiresAt: Int64, clearer: Bool
        enum CodingKeys: String, CodingKey {
            case schema = "schema_version", path, field, version, copyID = "copy_id", ttl, expiresAt = "expires_at", clearer
        }
    }

    private struct ClearWire: Decodable {
        let schema: Int, copyID: String, cleared: Bool, code: String?
        enum CodingKeys: String, CodingKey { case schema = "schema_version", copyID = "copy_id", cleared, code }
    }

    private struct ClearErrorWire: Decodable {
        struct Failure: Decodable {
            let code: String, exitCode: Int32
            enum CodingKeys: String, CodingKey { case code, exitCode = "exit_code" }
        }
        let schema: Int, error: Failure
        enum CodingKeys: String, CodingKey { case schema = "schema_version", error }
    }

    private struct WriteWire: Decodable {
        let schema: Int, path: String, field: String?, version: String, fieldCount: Int, ok: Bool, verified: Bool
        enum CodingKeys: String, CodingKey {
            case schema = "schema_version", path, field, version, fieldCount = "field_count", ok, verified
        }
    }
}
#endif