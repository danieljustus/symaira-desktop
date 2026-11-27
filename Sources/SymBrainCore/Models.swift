// Models — Decodable types matching the exact JSON output of `symbrain --json`.

import Foundation

// MARK: - version --json

/// Result of `symbrain version --json`.
public struct VersionInfo: Decodable, Sendable, Equatable {
    public let tool: String
    public let version: String
    public let schemaVersion: Int
    public let goVersion: String?
    public let os: String?
    public let arch: String?
}

// MARK: - doctor --json

/// Full result of `symbrain doctor --json`.
public struct BrainDoctorReport: Decodable, Sendable {
    public let configDir: DirStatus
    public let dataDir: DirStatus
    public let cacheDir: DirStatus
    public let config: ConfigStatus
    public let servers: [ServerStatus]
    public let profiles: [String]
    public let harnesses: [HarnessStatus]
    /// Installed optional binaries reported by `symbrain doctor --json`.
    /// Older CLI versions omit this additive field.
    public let managedModules: [ManagedModuleStatus]?
}

/// One installed optional module binary in the managed directory.
public struct ManagedModuleStatus: Decodable, Sendable {
    public let module: String
    public let binary: String
    public let installed: Bool
    public let path: String
    public let provenance: ManagedBinaryProvenance?
}

/// The exact provenance sidecar recorded beside a managed module binary.
public struct ManagedBinaryProvenance: Decodable, Sendable, Equatable {
    public let binary: String
    public let source: String
    public let version: String
    public let repo: String?
    public let receiverCommit: String?
    public let moduleDir: String?
    public let builder: String?
    public let builtAt: String?
    /// Stored with the standard `binarySha256` spelling so
    /// `.convertFromSnakeCase` decodes `binary_sha256` correctly.
    public let binarySha256: String

    /// Compatibility spelling used by the existing module detail views.
    public var binarySHA256: String { binarySha256 }

    public var isBrainSource: Bool { source == "brain-source" }
    public var formattedBuiltAt: String? { builtAt.map(formatModuleTimestamp) }
}

public struct DirStatus: Decodable, Sendable {
    public let path: String
    public let exists: Bool
}

public struct ConfigStatus: Decodable, Sendable {
    public let path: String
    public let exists: Bool
    public let parsed: Bool
    public let error: String?
}

public struct ServerStatus: Decodable, Sendable {
    public let name: String
    public let binary: String
    public let found: Bool
    public let path: String?
    public let version: String?
    public let probeError: String?
    public let installHint: String?
}

public struct HarnessStatus: Decodable, Sendable {
    public let name: String
    public let configPath: String
    public let configFound: Bool
    public let configParsed: Bool
    /// Whether symbrain can register an MCP entry in this harness at all.
    /// A capability-only harness (skills or instructions, no MCP config) is
    /// never installable and must not be offered as merely uninstalled.
    public let supportsMcpInstall: Bool
    public let installed: Bool
    public let profile: String?
    public let profileExists: Bool
    public let profileMissing: Bool
}

// MARK: - profile list --json

/// One entry from `symbrain profile list --json`.
/// One `profile list --json` entry. A profile that fails to load is still
/// listed, carrying only `name` and `error` (#460).
public struct ProfileSummary: Decodable, Sendable, Identifiable {
    public let name: String
    public let description: String
    public let servers: [ProfileServerRef]
    public let error: String?

    public var id: String { name }

    private enum CodingKeys: String, CodingKey {
        case name, description, servers, error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        servers = try container.decodeIfPresent([ProfileServerRef].self, forKey: .servers) ?? []
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct ProfileServerRef: Decodable, Sendable {
    public let server: String
    public let enabled: Bool
    public let mode: String?
}

// MARK: - profile show <name> --json

/// Full result of `symbrain profile show <name> --json`.
public struct ProfileDetail: Decodable, Sendable {
    public let name: String
    public let description: String
    public let audit: AuditStatus?
    public let warnings: [String]?
    public let servers: [ProfileServerDetail]
}

public struct AuditStatus: Decodable, Sendable {
    public let enabled: Bool
}

public struct ProfileServerDetail: Decodable, Sendable {
    public let server: String
    public let enabled: Bool
    public let mode: String?
    public let toolsAllow: [String]?
    public let toolsDeny: [String]?
    public let note: String?
    public let effectivePolicy: EffectivePolicy?
}

public struct EffectivePolicy: Decodable, Sendable {
    public let server: String
    public let enabled: Bool
    public let mode: String?
    public let exposed: [String]
    public let hidden: [String]
    public let unknown: [String]
}

// MARK: - sync --json

/// Top-level result of `symbrain sync --json`.
public struct SyncSummary: Decodable, Sendable {
    public let targets: [SyncTargetStatus]
    public let skills: [SyncSkillResult]
}

/// Per-harness target status from `symbrain sync --json`.
public struct SyncTargetStatus: Decodable, Sendable, Identifiable {
    public let name: String
    public let path: String
    public let status: String
    public let message: String?

    public var id: String { name }
}

/// One skill result from `symbrain sync --json`.
/// The CLI emits `target` (not `name`) and may omit `duration_ms`.
public struct SyncSkillResult: Decodable, Sendable, Identifiable {
    public let name: String
    public let status: String
    public let message: String?
    public let durationMs: Int64?

    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name = "target"
        case status
        case message
        case durationMs
    }
}

// MARK: - Audit log entry

/// One JSONL audit record, matching the Go `audit.Entry` shape.
public struct AuditEntry: Decodable, Sendable, Identifiable {
    public let timestamp: String
    public let profile: String
    public let server: String
    public let tool: String
    public let durationMs: Int64
    public let status: String
    public let argKeys: String?
    public let argValues: String?

    /// Stable identity for list/table rendering. A fresh UUID per access would
    /// change the row identity on every redraw and break selection.
    public var id: String {
        "\(timestamp)-\(profile)-\(server)-\(tool)-\(status)-\(durationMs)"
    }

    /// Parsed date from the RFC3339Nano timestamp.
    public var parsedDate: Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: timestamp)
    }

    /// Formatted local time string.
    public var formattedTime: String {
        guard let date = parsedDate else { return timestamp }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}
