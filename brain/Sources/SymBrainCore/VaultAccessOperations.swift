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

public protocol VaultClipboardOperating: Sendable {
    func copy(path: String, field: String, version: String, profile: String?) async throws -> VaultCopyReceipt
    func clipboardClear(copyID: String, profile: String?) async throws -> Bool
}

public protocol VaultPresenceUnlocking: Sendable {
    func unlockPresence(ttl: String, profile: String?) async throws
}

extension VaultValueClient: VaultClipboardOperating, VaultAccessWriting, VaultPresenceUnlocking {
    public func copy(path: String, field: String, version: String, profile: String?) async throws -> VaultCopyReceipt {
        try Self.checkTarget(path: path, field: field, version: version)
        let result = try await run(command: ["access", "copy", path, "--field", field,
                                             "--expect-version", version, "--ttl", "30s",
                                             "--timeout", "\(Int(VaultBoundValueRunner.approvalTimeoutSeconds))s", "--json"],
                                   profile: profile)
        return try Self.decode(result, as: CopyWire.self) { wire in
            guard result.exitCode == 0, wire.schema == 1, wire.path == path, wire.field == field,
                  wire.version == version, wire.ttl == 30, Self.validCopyID(wire.copyID), wire.expiresAt > 0,
                  wire.expiresAt <= 253402300799 else { throw VaultValueError.invalidResponse }
            return VaultCopyReceipt(copyID: wire.copyID, expiresAt: Date(timeIntervalSince1970: Double(wire.expiresAt)),
                                    clearerStarted: wire.clearer)
        }
    }

    public func clipboardClear(copyID: String, profile: String?) async throws -> Bool {
        guard Self.validCopyID(copyID) else { throw VaultValueError.invalidResponse }
        let result = try await run(command: ["access", "clipboard-clear", "--copy-id", copyID, "--json"], profile: profile)
        return try Self.decode(result, as: ClearWire.self) { wire in
            guard wire.schema == 1, wire.copyID == copyID,
                  (wire.cleared ? result.exitCode == 0 && wire.code == nil
                                : result.exitCode == 1 && wire.code == "clipboard_not_ours") else {
                throw VaultValueError.invalidResponse
            }
            return wire.cleared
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

    private static func hexToken(_ token: String) -> Bool {
        token.utf8.count == 16 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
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

    private struct WriteWire: Decodable {
        let schema: Int, path: String, field: String?, version: String, fieldCount: Int, ok: Bool, verified: Bool
        enum CodingKeys: String, CodingKey {
            case schema = "schema_version", path, field, version, fieldCount = "field_count", ok, verified
        }
    }
}
#endif