import Foundation

/// The memory backend Desktop will use next, as `symdesk memory status --json`
/// predicts it (plan P4). The app reads this instead of probing for the retired
/// `symmemory` program: since the P4 flip the Brain memory database is used
/// in-process whenever it exists. The command performs no write (it migrates
/// nothing, changes no file mode and creates, removes, locks or changes no
/// database, `-wal`, `-shm` or directory entry) and never opens the user's
/// database with SQLite, so reading it is safe whenever Discover opens. It
/// reads the schema from a private snapshot copy (temporary space, removed
/// afterwards, at most 512 MiB). Where no snapshot can be had (`schema_check`
/// `too_large`, `changed_during_check` or `copy_unreadable`) it reports
/// `unchecked`, a conservative answer: the database was not inspected, and the
/// next memory command may well open it. It is a prediction and can differ if
/// the database changes before the next memory command.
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
    /// How the look at the database got on, the reason behind `schemaState`:
    /// `read`, `too_large`, `changed_during_check`, `not_readable` or
    /// `copy_unreadable`. `nil` when no file was looked at, and for a `symdesk`
    /// that predates the field.
    public let schemaCheck: String?
    /// What the next memory command does to the schema: `none`,
    /// `migrate_on_first_use` (an older database is updated by the first
    /// command that opens it) or `refuse`. `nil` for a `symdesk` that predates
    /// the field.
    public let schemaAction: String?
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
        schemaCheck: String? = nil,
        schemaAction: String? = nil,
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
        self.schemaCheck = schemaCheck
        self.schemaAction = schemaAction
        self.embeddedError = embeddedError
        self.processTool = processTool
        self.reason = reason
    }

    /// What the app shows, independent of the wording of the CLI's texts. One
    /// case per state the status can report that needs different words or a
    /// different next step; the card never collapses two of them.
    public enum Kind: Equatable, Sendable, CaseIterable {
        /// `auto`: Brain's memory runs inside `symdesk` on the existing Brain
        /// database.
        case embedded
        /// The Brain database is from an older Brain: it is used in-process and
        /// the first memory command updates it. Status itself changes nothing.
        case embeddedWillUpdate
        /// `SYMDESK_MEMORY=embedded` with an existing database in use.
        case embeddedSelected
        /// `SYMDESK_MEMORY=embedded`, but Brain has not created the database
        /// yet (the first memory write creates it).
        case embeddedSelectedNoDatabase
        /// `auto`, no Brain database yet: the legacy `symmemory` program on
        /// PATH serves memory and Brain's takes over once its database exists.
        case process
        /// `auto` on a `symdesk` built without the embedded backend.
        case processOnly
        /// `SYMDESK_MEMORY=process`: the legacy program by choice.
        case processSelected
        /// `auto` fell back to the legacy program because the Brain database
        /// was written by a newer Brain.
        case processNeedsUpdate
        /// `auto` fell back to the legacy program because the Brain database
        /// could not be opened.
        case processUnreadable
        /// `auto` fell back to the legacy program because the Brain database
        /// could not be inspected (for example its folder is not readable).
        case processUnchecked
        /// As `processUnchecked`, but the folder is fine: the database could
        /// not be inspected without changing anything (busy, large, or no room
        /// for the temporary copy), and a real memory command may still open it.
        case processUncheckedNotInspected
        /// Brain's database was written by a newer Brain than this Desktop
        /// understands; memory stays off until Desktop is updated.
        case needsUpdate
        /// A Brain database exists but cannot be opened; memory is off.
        case unreadable
        /// The Brain database location cannot be inspected; memory is off.
        case unchecked
        /// As `unchecked`, but the folder is fine: the database could not be
        /// inspected without changing anything (busy, large, or no room for the
        /// temporary copy). Memory shows as off here; a real memory command may
        /// still open it.
        case uncheckedNotInspected
        /// No memory backend: Brain has not created a memory yet.
        case unavailable
        /// `SYMDESK_MEMORY=process` without a `symmemory` program on PATH.
        case processMissing
        /// This `symdesk` has no embedded backend and no `symmemory` program
        /// is available.
        case notBuiltIn
    }

    /// Whether `SYMDESK_MEMORY` selects a backend explicitly (not `auto`).
    public var isExplicitMode: Bool { mode != "auto" }

    /// The status could not inspect the database without changing something
    /// (too large to copy, files changing under it, no room or permission for
    /// the temporary copy): not a permission problem with the user's files, and
    /// a real memory command may still open the database.
    public var inspectionWasIncomplete: Bool {
        schemaState == "unchecked"
            && ["too_large", "changed_during_check", "copy_unreadable"].contains(schemaCheck ?? "")
    }

    public var kind: Kind {
        if !available {
            if mode == "process" { return .processMissing }
            if !embeddedCompiled || schemaState == "not_compiled" { return .notBuiltIn }
            switch schemaState {
            case "newer": return .needsUpdate
            case "unchecked": return inspectionWasIncomplete ? .uncheckedNotInspected : .unchecked
            case "unreadable": return .unreadable
            default:
                // A database that reads fine but cannot be opened (for example
                // an older schema in a read-only file) carries the failure.
                return embeddedError == nil ? .unavailable : .unreadable
            }
        }
        if backend == "embedded" {
            if schemaAction == "migrate_on_first_use" { return .embeddedWillUpdate }
            guard mode == "embedded" else { return .embedded }
            return databaseExists == true ? .embeddedSelected : .embeddedSelectedNoDatabase
        }
        if mode == "process" { return .processSelected }
        if !embeddedCompiled || schemaState == "not_compiled" { return .processOnly }
        switch schemaState {
        case "newer": return .processNeedsUpdate
        case "unchecked": return inspectionWasIncomplete ? .processUncheckedNotInspected : .processUnchecked
        case "unreadable": return .processUnreadable
        default: return embeddedError == nil ? .process : .processUnreadable
        }
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case backend
        case available
        case embeddedCompiled = "embedded_compiled"
        case databasePath = "database_path"
        case databaseExists = "database_exists"
        case schemaState = "schema_state"
        case schemaCheck = "schema_check"
        case schemaAction = "schema_action"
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
