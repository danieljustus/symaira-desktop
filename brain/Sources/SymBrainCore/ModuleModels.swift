// ModuleModels — Decodable types for the embedded Memory and Vault modules.
//
// These match the JSON emitted by `symbrain memory --output json ...` and
// `symvault --output json ...`.  Unlike the symbrain models they are decoded
// with a plain JSONDecoder and explicit snake_case CodingKeys: both tools
// return free-form dictionaries (memory metadata, vault fields) whose keys
// must survive verbatim, and `.convertFromSnakeCase` would rewrite those keys
// too ("api_key" -> "apiKey").

import Foundation

// MARK: - BrainJSONValue

/// A loosely typed JSON value, used for free-form dictionaries where the CLI
/// does not promise a fixed value type (memory metadata, vault fields).
public enum BrainJSONValue: Decodable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: BrainJSONValue])
    case array([BrainJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: BrainJSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([BrainJSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    /// A single-line-ish rendering for table cells and detail rows.
    public var displayString: String {
        switch self {
        case .string(let value): value
        case .number(let value):
            value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .bool(let value): value ? "true" : "false"
        case .object(let value):
            value.keys.sorted()
                .map { "\($0): \(value[$0]?.displayString ?? "")" }
                .joined(separator: "\n")
        case .array(let value): value.map(\.displayString).joined(separator: ", ")
        case .null: "—"
        }
    }

    public var isEmpty: Bool {
        displayString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Timestamps

/// Formats an RFC3339 timestamp emitted by the Go CLIs for display in local
/// time.  Both tools mix fractional-second and offset variants, so several
/// parse options are attempted before falling back to the raw string.
public func formatModuleTimestamp(_ raw: String) -> String {
    guard let date = parseModuleTimestamp(raw) else { return raw }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    formatter.timeZone = .current
    return formatter.string(from: date)
}

/// Parses an RFC3339 timestamp with or without fractional seconds.
public func parseModuleTimestamp(_ raw: String) -> Date? {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFraction.date(from: raw) { return date }

    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: raw)
}

// MARK: - Text reports

/// Picks the text to show for a CLI command that has no JSON mode.
///
/// stdout wins whenever it carries content: commands like `doctor` exit
/// non-zero on a failing check and print their usage text to stderr, which
/// would bury the report itself.
func reportText(stdout: String, stderr: String) -> String {
    let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if !out.isEmpty { return out }
    let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return err.isEmpty ? "No output." : err
}

// MARK: - Memory records

/// One entry from `symbrain memory list --output json`.
public struct MemoryRecord: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let content: String
    public let scope: String
    public let metadata: [String: BrainJSONValue]?
    public let createdAt: String
    public let updatedAt: String?
    public let createdBy: String?
    public let consolidationStatus: String?
    public let reviewStatus: String?
    public let tier: String?
    public let importance: Double?
    public let decayFactor: Double?
    public let accessCount: Int?
    public let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case content
        case scope
        case metadata
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case createdBy = "created_by"
        case consolidationStatus = "consolidation_status"
        case reviewStatus = "review_status"
        case tier
        case importance
        case decayFactor = "decay_factor"
        case accessCount = "access_count"
        case expiresAt = "expires_at"
    }

    public var formattedCreatedAt: String { formatModuleTimestamp(createdAt) }

    /// The tier reported by the CLI, normalised for display: older records
    /// were written before tiers existed and report an empty string.
    public var displayTier: String {
        guard let tier, !tier.isEmpty else { return "untiered" }
        return tier
    }

    /// Metadata rendered as sorted key/value pairs for the detail panel.
    public var metadataPairs: [(key: String, value: String)] {
        guard let metadata else { return [] }
        return metadata.keys.sorted().compactMap { key in
            guard let value = metadata[key], !value.isEmpty else { return nil }
            return (key, value.displayString)
        }
    }
}

/// One hit from `symbrain memory search <query> --output json`.
public struct MemorySearchHit: Decodable, Sendable, Identifiable, Equatable {
    public let memory: MemoryRecord
    public let similarityScore: Double?

    enum CodingKeys: String, CodingKey {
        case memory
        case similarityScore = "similarity_score"
    }

    public var id: String { memory.id }
}

/// One entry from `symbrain memory rules --output json`.
public struct MemoryRule: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let content: String
    public let scope: String
    public let metadata: [String: BrainJSONValue]?
    public let createdAt: String
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case content
        case scope
        case metadata
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public var formattedCreatedAt: String { formatModuleTimestamp(createdAt) }
}

/// Result of `symbrain memory query-log --output json` — the tool-call log.
public struct MemoryQueryLog: Decodable, Sendable, Equatable {
    public let totalQueries: Int
    public let toolBreakdown: [String: Int]?
    public let actorBreakdown: [String: Int]?
    public let recentEntries: [MemoryQueryLogEntry]?

    enum CodingKeys: String, CodingKey {
        case totalQueries = "total_queries"
        case toolBreakdown = "tool_breakdown"
        case actorBreakdown = "actor_breakdown"
        case recentEntries = "recent_entries"
    }

    public var entries: [MemoryQueryLogEntry] { recentEntries ?? [] }

    /// Tool counts sorted by frequency, then name — stable ordering for the UI.
    public var toolCounts: [(name: String, count: Int)] {
        sortedCounts(toolBreakdown)
    }

    public var actorCounts: [(name: String, count: Int)] {
        sortedCounts(actorBreakdown)
    }

    private func sortedCounts(_ source: [String: Int]?) -> [(name: String, count: Int)] {
        guard let source else { return [] }
        return source
            .map { (name: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                lhs.count == rhs.count ? lhs.name < rhs.name : lhs.count > rhs.count
            }
    }
}

/// One recorded query from `symbrain memory query-log --output json`.
public struct MemoryQueryLogEntry: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let actor: String?
    public let tool: String
    public let queryText: String?
    public let params: String?
    public let durationMs: Int64?
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case actor
        case tool
        case queryText = "query_text"
        case params
        case durationMs = "duration_ms"
        case createdAt = "created_at"
    }

    public var formattedCreatedAt: String { formatModuleTimestamp(createdAt) }
}

// MARK: - Vault entries

/// One entry from `symvault list --output json`.
public struct VaultEntrySummary: Decodable, Sendable, Identifiable, Equatable {
    public let path: String
    public let type: String?
    public let usageHint: String?
    public let autoRotate: Bool?
    public let hasValue: Bool?
    public let fieldCount: Int?

    enum CodingKeys: String, CodingKey {
        case path
        case type
        case usageHint = "usage_hint"
        case autoRotate = "auto_rotate"
        case hasValue = "has_value"
        case fieldCount = "field_count"
    }

    public var id: String { path }

    /// Last path component — the entry name shown in the list.
    public var title: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// First path component — the folder the entry is grouped under.
    public var group: String {
        let parts = path.split(separator: "/")
        return parts.count > 1 ? String(parts[0]) : "General"
    }
}

/// The TOTP block of `symvault get <path> --output json`.
public struct VaultTOTP: Decodable, Sendable, Equatable {
    public let code: String
    public let period: Int?
    public let remaining: Int?
}

/// Result of `symvault get <path> --output json`.
///
/// The CLI has emitted both lower- and upper-cased top-level keys across
/// versions, so both spellings are accepted.
public struct VaultEntryDetail: Decodable, Sendable, Equatable {
    public let path: String
    public let modified: String?
    public let fields: [String: BrainJSONValue]
    public let totp: VaultTOTP?
    public let type: String?
    public let usageHint: String?
    public let autoRotate: Bool?
    public let expiresAt: String?

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        func value<T: Decodable>(_ type: T.Type, _ lower: String, _ upper: String) throws -> T? {
            if let found = try container.decodeIfPresent(type, forKey: AnyKey(lower)) {
                return found
            }
            return try container.decodeIfPresent(type, forKey: AnyKey(upper))
        }
        path = try value(String.self, "path", "Path") ?? ""
        modified = try value(String.self, "modified", "Modified")
        fields = try value([String: BrainJSONValue].self, "fields", "Fields") ?? [:]
        totp = try value(VaultTOTP.self, "totp", "TOTP")
        type = try value(String.self, "type", "Type")
        usageHint = try value(String.self, "usage_hint", "UsageHint")
        autoRotate = try value(Bool.self, "auto_rotate", "AutoRotate")
        expiresAt = try value(String.self, "expires_at", "ExpiresAt")
    }

    public init(
        path: String,
        modified: String?,
        fields: [String: BrainJSONValue],
        totp: VaultTOTP? = nil,
        type: String? = nil,
        usageHint: String? = nil,
        autoRotate: Bool? = nil,
        expiresAt: String? = nil
    ) {
        self.path = path
        self.modified = modified
        self.fields = fields
        self.totp = totp
        self.type = type
        self.usageHint = usageHint
        self.autoRotate = autoRotate
        self.expiresAt = expiresAt
    }

    /// The entry's primary secret, using symvault's type-specific field mapping.
    public var primarySecret: (field: String, value: String)? {
        let mappedField: String? = {
            switch type?.lowercased() {
            case "api_key": return "api_key"
            case "bearer_token": return "token"
            case "basic_auth": return "basic_auth"
            case "ssh_key": return "private_key"
            case "certificate": return "cert_pem"
            case "database_url": return "connection_string"
            case "totp_seed": return "seed"
            case "payment": return "card_number"
            case "password", "custom", nil: return "password"
            default: return nil
            }
        }()
        if let mappedField, let value = fields[mappedField]?.displayString, !value.isEmpty {
            return (mappedField, value)
        }
        // A typed basic-auth entry must use its dedicated primary field;
        // falling back to `password` would select the wrong field on readback.
        if type?.lowercased() == "basic_auth" { return nil }
        // Older symvault versions omitted `type`; retain compatibility with
        // their documented conventional field names without treating metadata
        // such as username or URL as secret material.
        for key in ["password", "secret", "token", "api_key", "private_key", "cert_pem", "connection_string", "database_url", "seed", "card_number", "cvc", "iban", "basic_auth"] {
            if let value = fields[key]?.displayString, !value.isEmpty {
                return (key, value)
            }
        }
        return nil
    }

    /// Field rows sorted with the secret first, then alphabetically.
    public var sortedFields: [(key: String, value: String, isSensitive: Bool)] {
        let secretField = primarySecret?.field
        return fields.keys.sorted { lhs, rhs in
            if lhs == secretField { return true }
            if rhs == secretField { return false }
            return lhs < rhs
        }
        .compactMap { key in
            guard let value = fields[key], !value.isEmpty else { return nil }
            return (key, value.displayString, VaultFieldSecurity.isSensitive(key))
        }
    }

    public var formattedModified: String? {
        modified.map(formatModuleTimestamp)
    }
}

/// Non-secret fields accepted by the documented `symvault add` and `set` surfaces.
/// Secret material is kept separate and is never included in confirmations.
public struct VaultCredentialDraft: Sendable, Equatable {
    public var path: String
    public var type: String
    public var secret: String
    public var username: String
    public var url: String
    public var notes: String
    public var usageHint: String
    public var autoRotate: Bool
    public var expiresAt: String
    public var totpSecret: String
    public var totpIssuer: String
    public var totpAccount: String

    public init(path: String, type: String = "password", secret: String = "", username: String = "", url: String = "", notes: String = "", usageHint: String = "", autoRotate: Bool = false, expiresAt: String = "", totpSecret: String = "", totpIssuer: String = "", totpAccount: String = "") {
        self.path = path; self.type = type; self.secret = secret; self.username = username; self.url = url
        self.notes = notes; self.usageHint = usageHint; self.autoRotate = autoRotate; self.expiresAt = expiresAt
        self.totpSecret = totpSecret; self.totpIssuer = totpIssuer; self.totpAccount = totpAccount
    }
}

/// Submitted and service-confirmed metadata remain distinguishable; no secret
/// value is retained or returned.
public struct VaultCreateConfirmation: Sendable, Equatable {
    public let submittedPath: String
    public let confirmedPath: String
    public let confirmedFieldCount: Int
    public let confirmedHasValue: Bool

    public init(submittedPath: String, confirmedPath: String, confirmedFieldCount: Int, confirmedHasValue: Bool) {
        self.submittedPath = submittedPath
        self.confirmedPath = confirmedPath
        self.confirmedFieldCount = confirmedFieldCount
        self.confirmedHasValue = confirmedHasValue
    }
}

/// Sanitized result of a human-initiated set operation.
public struct VaultSetConfirmation: Sendable, Equatable {
    public let submittedPath: String
    public let submittedField: String
    public let confirmedPath: String
    public let confirmedField: String?
    public let confirmedValueMatches: Bool
    public let confirmedFieldCount: Int
    public let confirmedHasValue: Bool

    public init(submittedPath: String, submittedField: String, confirmedPath: String,
                confirmedField: String?, confirmedValueMatches: Bool,
                confirmedFieldCount: Int, confirmedHasValue: Bool) {
        self.submittedPath = submittedPath
        self.submittedField = submittedField
        self.confirmedPath = confirmedPath
        self.confirmedField = confirmedField
        self.confirmedValueMatches = confirmedValueMatches
        self.confirmedFieldCount = confirmedFieldCount
        self.confirmedHasValue = confirmedHasValue
    }
}

/// Sanitized result of a human-initiated delete operation.
public struct VaultDeleteConfirmation: Sendable, Equatable {
    public let submittedPath: String
    public let confirmedPath: String
    public let confirmedAbsent: Bool

    public init(submittedPath: String, confirmedPath: String, confirmedAbsent: Bool) {
        self.submittedPath = submittedPath
        self.confirmedPath = confirmedPath
        self.confirmedAbsent = confirmedAbsent
    }
}

/// Explicit intent required when copying vault values.
public enum VaultCopyIntent: Sendable, Equatable {
    case ordinary
    case revealedSensitive
}

/// Classifies vault field names that must stay masked until revealed.
public enum VaultFieldSecurity {
    public static func isSensitive(_ field: String) -> Bool {
        let key = field.lowercased()
        return [
            "password", "secret", "token", "api_key", "private_key", "totp",
            "certificate", "cert_pem", "database_url", "connection_string", "seed", "basic_auth",
            "card_number", "cvc", "iban", "key", "passwd", "pwd",
        ]
        .contains { key.contains($0) }
    }
}

// MARK: - Vault approval review

/// Sanitized pending approval request returned by `symvault approval list`.
public struct VaultApprovalRequest: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let agentName: String
    public let path: String
    public let write: Bool
    public let reason: String
    public let createdAt: String
    public let expiresAt: String
    public let status: String
    enum CodingKeys: String, CodingKey { case id; case agentName = "agent_name"; case path, write, reason; case createdAt = "created_at"; case expiresAt = "expires_at"; case status }
    public var isPending: Bool { status == "pending" }
    public var isExpired: Bool { parseModuleTimestamp(expiresAt).map { $0 <= Date() } ?? true }
}

public struct VaultApprovalOutcome: Decodable, Sendable, Equatable {
    public let id: String
    public let status: String
    public let decidedAt: String?
    enum CodingKeys: String, CodingKey { case id, status; case decidedAt = "decided_at" }
}

public struct VaultApprovalSnapshot: Sendable, Equatable {
    public let request: VaultApprovalRequest
    /// Approval generation at review time; prevents late results from being
    /// published after selection, cancellation, or relock changed the pending state.
    public let generation: Int
    public init(request: VaultApprovalRequest, generation: Int = 0) {
        self.request = request
        self.generation = generation
    }
}

// MARK: - Vault intake review

public struct VaultIntakeResponse: Decodable, Sendable, Equatable {
    public let importID: String?
    public let results: [VaultIntakeFileResult]
    public init(importID: String?, results: [VaultIntakeFileResult]) { self.importID = importID; self.results = results }
    enum CodingKeys: String, CodingKey { case importID = "import_id"; case results }
}

public struct VaultIntakeFileResult: Decodable, Sendable, Equatable, Identifiable {
    public let file: String
    public let status: String
    public let reason: String?
    public let provenance: VaultIntakeProvenance?
    public let suggestions: [VaultIntakeSuggestion]
    public let duplicates: [String]
    public var id: String { file }
    public var isOK: Bool { status == "ok" }
    public init(file: String, status: String, reason: String?, provenance: VaultIntakeProvenance?, suggestions: [VaultIntakeSuggestion], duplicates: [String]) { self.file = file; self.status = status; self.reason = reason; self.provenance = provenance; self.suggestions = suggestions; self.duplicates = duplicates }
    enum CodingKeys: String, CodingKey { case file, status, reason, provenance, suggestions, duplicates }
    /// The CLI omits `suggestions` and `duplicates` when they are empty
    /// (`duplicates` for every source without duplicates, `suggestions` for
    /// error results), so both decode as empty lists when absent.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file); status = try c.decode(String.self, forKey: .status)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        provenance = try c.decodeIfPresent(VaultIntakeProvenance.self, forKey: .provenance)
        suggestions = try c.decodeIfPresent([VaultIntakeSuggestion].self, forKey: .suggestions) ?? []
        duplicates = try c.decodeIfPresent([String].self, forKey: .duplicates) ?? []
    }
}

public struct VaultIntakeProvenance: Decodable, Sendable, Equatable {
    public let sourcePath: String
    public let sourceName: String
    public let sourceType: String
    public let size: Int64
    public let sha256: String
    enum CodingKeys: String, CodingKey { case sourcePath = "source_path"; case sourceName = "source_name"; case sourceType = "source_type"; case size; case sha256 }
}

public struct VaultIntakeSuggestion: Decodable, Sendable, Equatable, Identifiable {
    public let path: String
    public let field: String
    public let confidence: Double
    public let warning: String?
    public let attachment: Bool
    public var id: String { "\(path)/\(field)" }
    enum CodingKeys: String, CodingKey { case path, field, confidence, warning, attachment }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path); field = try c.decode(String.self, forKey: .field)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0
        warning = try c.decodeIfPresent(String.self, forKey: .warning)
        attachment = try c.decodeIfPresent(Bool.self, forKey: .attachment) ?? false
    }
}

public struct VaultIntakeReviewDraft: Sendable, Equatable, Identifiable {
    public let file: String; public let sourceName: String; public let sourceType: String; public let sha256: String; public let size: Int64
    public var targetPath: String; public var fields: [String: String]; public var keepAttachment: Bool; public let warnings: [String]
    public var id: String { file }
    public init(result: VaultIntakeFileResult) {
        file = result.file; sourceName = result.provenance?.sourceName ?? URL(fileURLWithPath: result.file).lastPathComponent
        sourceType = result.provenance?.sourceType ?? "unknown"; sha256 = result.provenance?.sha256 ?? ""; size = result.provenance?.size ?? 0
        targetPath = result.suggestions.first(where: { !$0.attachment })?.path ?? result.suggestions.first?.path ?? Self.stem(from: sourceName)
        var values: [String: String] = [:]; var warningValues: [String] = []
        for suggestion in result.suggestions where !suggestion.attachment { if values[suggestion.field] == nil { values[suggestion.field] = "" }; if let warning = suggestion.warning, !warning.isEmpty { warningValues.append(warning) } }
        fields = values; keepAttachment = result.suggestions.contains(where: { $0.attachment }); warnings = warningValues
    }
    public static func stem(from name: String) -> String { let base = (name as NSString).deletingPathExtension; return base.isEmpty ? "entry" : base }
}

public struct VaultIntakeReviewSnapshot: Sendable, Equatable {
    public let importID: String
    public let sourceFiles: [VaultIntakeSourceSnapshot]
    public let drafts: [VaultIntakeReviewDraft]

    public init(importID: String, sourceFiles: [VaultIntakeSourceSnapshot], drafts: [VaultIntakeReviewDraft]) {
        self.importID = importID
        self.sourceFiles = sourceFiles
        self.drafts = drafts
    }
}

public struct VaultIntakeSourceSnapshot: Sendable, Equatable, Identifiable {
    public let path: String
    public let size: Int64
    public let modified: Date?
    public let sha256: String
    public var id: String { path }

    public init(path: String, size: Int64, modified: Date?, sha256: String) {
        self.path = path
        self.size = size
        self.modified = modified
        self.sha256 = sha256
    }
}
