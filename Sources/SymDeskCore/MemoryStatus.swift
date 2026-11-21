import Foundation

/// The memory backend Desktop uses, as `symdesk memory status --json` reports
/// it (plan P4). The app reads this instead of probing for the retired
/// `symmemory` program: since the P4 flip the Brain memory database is used
/// in-process whenever it exists.
///
/// `available == false` is a normal answer, not an error: Desktop works
/// without Brain and only the memory features are off.
public struct MemoryStatus: Codable, Equatable, Sendable {
    /// The configured selection: `auto` (default), `embedded` or `process`.
    public let mode: String
    /// The backend in use: `embedded`, `process` or `none`.
    public let backend: String
    public let available: Bool
    /// Whether this `symdesk` build carries the embedded Brain memory.
    public let embeddedCompiled: Bool
    public let databasePath: String?
    /// `nil` when the database could not be inspected.
    public let databaseExists: Bool?
    /// `not_compiled`, `unchecked`, `absent`, `current`, `older`, `newer` or
    /// `unreadable`.
    public let schemaState: String
    /// Why the embedded store could not be used although it was tried.
    public let embeddedError: String?
    /// Whether a `symmemory` program is on PATH.
    public let processTool: Bool
    /// Why no backend is available; `nil` when one is.
    public let reason: String?

    public init(
        mode: String,
        backend: String,
        available: Bool,
        embeddedCompiled: Bool,
        databasePath: String? = nil,
        databaseExists: Bool? = nil,
        schemaState: String,
        embeddedError: String? = nil,
        processTool: Bool,
        reason: String? = nil
    ) {
        self.mode = mode
        self.backend = backend
        self.available = available
        self.embeddedCompiled = embeddedCompiled
        self.databasePath = databasePath
        self.databaseExists = databaseExists
        self.schemaState = schemaState
        self.embeddedError = embeddedError
        self.processTool = processTool
        self.reason = reason
    }

    /// What the app shows, independent of the wording of the CLI's texts.
    public enum Kind: Equatable, Sendable {
        /// Brain's memory runs inside `symdesk`.
        case embedded
        /// The legacy `symmemory` program on PATH.
        case process
        /// Brain's database was written by a newer Brain than this Desktop
        /// understands; memory stays off until Desktop is updated.
        case needsUpdate
        /// No memory backend: Brain has not created a memory yet.
        case unavailable
    }

    public var kind: Kind {
        if available {
            return backend == "embedded" ? .embedded : .process
        }
        return schemaState == "newer" ? .needsUpdate : .unavailable
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case backend
        case available
        case embeddedCompiled = "embedded_compiled"
        case databasePath = "database_path"
        case databaseExists = "database_exists"
        case schemaState = "schema_state"
        case embeddedError = "embedded_error"
        case processTool = "process_tool"
        case reason
    }
}

extension DeskCore {
    /// Reads `symdesk memory status --json`. Throws for a `symdesk` that
    /// predates the command; callers treat that as "status unknown".
    public func memoryStatus() async throws -> MemoryStatus {
        try await runDecoding(MemoryStatus.self, arguments: ["memory", "status", "--json"] + vaultArgs)
    }
}
