import XCTest
@testable import SymDeskCore
import SymairaCLIRunner
import SymairaToolKit

/// `symaira memory status --json` (plan P4): decoding of every state the CLI
/// reports, the view-facing `kind`, and the arguments the core runs. The JSON
/// samples are the shapes `memory_port::status_at` serializes (snake_case).
final class MemoryStatusTests: XCTestCase {
    private func decode(_ json: String) throws -> MemoryStatus {
        try JSONDecoder().decode(MemoryStatus.self, from: Data(json.utf8))
    }

    func testEmbeddedStoreDecodes() throws {
        let status = try decode("""
        {"mode":"auto","backend":"embedded","available":true,"embedded_compiled":true,
         "database_path":"/Users/x/.local/share/symbrain/memory/default.db","database_exists":true,
         "schema_state":"current","embedded_error":null,"process_tool":false,"reason":null}
        """)
        XCTAssertEqual(status.kind, .embedded)
        XCTAssertEqual(status.mode, "auto")
        XCTAssertEqual(status.databasePath, "/Users/x/.local/share/symbrain/memory/default.db")
        XCTAssertEqual(status.databaseExists, true)
        XCTAssertEqual(status.schemaState, "current")
        XCTAssertTrue(status.embeddedCompiled)
        XCTAssertFalse(status.processTool)
        XCTAssertNil(status.reason)
    }

    func testProcessFallbackDecodes() throws {
        let status = try decode("""
        {"mode":"auto","backend":"process","available":true,"embedded_compiled":true,
         "database_path":"/d/default.db","database_exists":false,"schema_state":"absent",
         "embedded_error":null,"process_tool":true,"reason":null}
        """)
        XCTAssertEqual(status.kind, .process)
        XCTAssertEqual(status.databaseExists, false)
        XCTAssertTrue(status.processTool)
    }

    /// Desktop without Brain: nothing available is a normal answer.
    func testUnavailableWithoutBrainDecodes() throws {
        let status = try decode("""
        {"mode":"auto","backend":"none","available":false,"embedded_compiled":true,
         "database_path":"/d/default.db","database_exists":false,"schema_state":"absent",
         "embedded_error":null,"process_tool":false,"reason":"symmemory not found on PATH"}
        """)
        XCTAssertEqual(status.kind, .unavailable)
        XCTAssertEqual(status.reason, "symmemory not found on PATH")
        XCTAssertFalse(status.available)
    }

    func testNewerBrainSchemaNeedsAnUpdate() throws {
        let status = try decode("""
        {"mode":"auto","backend":"none","available":false,"embedded_compiled":true,
         "database_path":"/d/default.db","database_exists":true,"schema_state":"newer",
         "embedded_error":"memory database /d/default.db was written by a newer symbrain",
         "process_tool":false,"reason":"symmemory not found on PATH; embedded memory unavailable: newer"}
        """)
        XCTAssertEqual(status.kind, .needsUpdate)
        XCTAssertNotNil(status.embeddedError)
    }

    // MARK: view state per reported state (P4 review I-2)
    //
    // `kind` must not collapse states: each of these has its own words and
    // next step on the Discover card.

    private func json(
        mode: String = "auto", backend: String, available: Bool, compiled: Bool = true,
        exists: String = "true", schema: String, error: String = "null", tool: Bool = false,
        reason: String = "null", action: String? = nil, check: String? = nil
    ) -> String {
        let schemaAction = action.map { "\"schema_action\":\"\($0)\"," } ?? ""
        let schemaCheck = check.map { "\"schema_check\":\"\($0)\"," } ?? ""
        return """
        {"mode":"\(mode)","backend":"\(backend)","available":\(available),"embedded_compiled":\(compiled),
         "database_path":"/d/default.db","database_exists":\(exists),"schema_state":"\(schema)",\(schemaCheck)\(schemaAction)
         "embedded_error":\(error),"process_tool":\(tool),"reason":\(reason)}
        """
    }

    func testNewerSchemaWithAUsableProcessToolIsNotTheNoDatabaseYetState() throws {
        let status = try decode(json(
            backend: "process", available: true, schema: "newer", error: "\"newer symbrain\"", tool: true
        ))
        // The database exists and is refused; the legacy program only covers
        // for it. This is not "takes over once Brain has created a memory".
        XCTAssertEqual(status.kind, .processNeedsUpdate)
    }

    func testUnreadableAndUncheckedAreTheirOwnStates() throws {
        let unreadable = try decode(json(
            backend: "none", available: false, schema: "unreadable",
            error: "\"failed to inspect memory database\"", reason: "\"x\""
        ))
        XCTAssertEqual(unreadable.kind, .unreadable)
        let unchecked = try decode(json(
            backend: "none", available: false, exists: "null", schema: "unchecked",
            error: "\"failed to inspect memory database\"", reason: "\"x\""
        ))
        XCTAssertEqual(unchecked.kind, .unchecked)
        XCTAssertNil(unchecked.databaseExists)
        let unreadableFallback = try decode(json(
            backend: "process", available: true, schema: "unreadable", error: "\"x\"", tool: true
        ))
        XCTAssertEqual(unreadableFallback.kind, .processUnreadable)
        let uncheckedFallback = try decode(json(
            backend: "process", available: true, exists: "null", schema: "unchecked", error: "\"x\"", tool: true
        ))
        XCTAssertEqual(uncheckedFallback.kind, .processUnchecked)
    }

    /// P4-fix5 R3-I-3: `schema_check` tells a look that could not be done
    /// without changing anything from a real permission problem. A status
    /// without the field (an older symdesk) stays the permission state.
    func testSchemaCheckSeparatesAnIncompleteLookFromAPermissionProblem() throws {
        for check in ["too_large", "changed_during_check", "copy_unreadable"] {
            let off = try decode(json(
                backend: "none", available: false, schema: "unchecked", error: "\"x\"", check: check
            ))
            XCTAssertEqual(off.schemaCheck, check)
            XCTAssertTrue(off.inspectionWasIncomplete, check)
            XCTAssertEqual(off.kind, .uncheckedNotInspected, check)
            let fallback = try decode(json(
                backend: "process", available: true, schema: "unchecked", error: "\"x\"", tool: true, check: check
            ))
            XCTAssertEqual(fallback.kind, .processUncheckedNotInspected, check)
        }
        for check in [nil, "not_readable", "read"] as [String?] {
            let off = try decode(json(
                backend: "none", available: false, exists: "null", schema: "unchecked", error: "\"x\"", check: check
            ))
            XCTAssertFalse(off.inspectionWasIncomplete, "\(String(describing: check))")
            XCTAssertEqual(off.kind, .unchecked, "\(String(describing: check))")
        }
        // A readable state keeps its own kind whatever the check says.
        let read = try decode(json(
            backend: "embedded", available: true, schema: "current", check: "read"
        ))
        XCTAssertEqual(read.schemaCheck, "read")
        XCTAssertEqual(read.kind, .embedded)
        let unreadable = try decode(json(
            backend: "none", available: false, schema: "unreadable", error: "\"x\"", check: "not_readable"
        ))
        XCTAssertEqual(unreadable.kind, .unreadable)
    }

    /// A database that reads fine but whose open failed (older schema in a
    /// read-only file, a symlinked directory) reports a readable schema state
    /// together with the failure; it is neither "no memory yet" nor embedded.
    func testAnOpenFailureOnAReadableSchemaIsUnreadable() throws {
        for schema in ["current", "older"] {
            let off = try decode(json(
                backend: "none", available: false, schema: schema,
                error: "\"failed to open memory database\"", reason: "\"x\""
            ))
            XCTAssertEqual(off.kind, .unreadable, schema)
            let fallback = try decode(json(
                backend: "process", available: true, schema: schema,
                error: "\"failed to open memory database\"", tool: true
            ))
            XCTAssertEqual(fallback.kind, .processUnreadable, schema)
        }
    }

    /// A `symdesk` that predates `schema_action` reports an older schema as
    /// embedded: without the field there is nothing to announce.
    func testOlderSchemaWithoutTheActionFieldIsEmbedded() throws {
        let status = try decode(json(backend: "embedded", available: true, schema: "older"))
        XCTAssertEqual(status.kind, .embedded)
        XCTAssertNil(status.schemaAction)
    }

    /// An older Brain database that the first memory command will update: it
    /// is predicted embedded and has its own state (the status itself writes
    /// nothing).
    func testOlderSchemaThatWillBeMigratedIsItsOwnState() throws {
        for mode in ["auto", "embedded"] {
            let status = try decode(json(
                mode: mode, backend: "embedded", available: true, schema: "older", action: "migrate_on_first_use"
            ))
            XCTAssertEqual(status.schemaAction, "migrate_on_first_use")
            XCTAssertEqual(status.kind, .embeddedWillUpdate, mode)
        }
    }

    /// `schema_action` only changes the embedded state: a refused database
    /// keeps the state its schema and error already give it.
    func testRefusedActionKeepsTheStateOfTheSchemaAndError() throws {
        let readOnly = try decode(json(
            backend: "none", available: false, schema: "older", error: "\"x\"", action: "refuse"
        ))
        XCTAssertEqual(readOnly.kind, .unreadable)
        let process = try decode(json(
            backend: "process", available: true, schema: "older", error: "\"x\"", tool: true, action: "refuse"
        ))
        XCTAssertEqual(process.kind, .processUnreadable)
        // Explicit `process` never opens the database, so nothing is announced.
        let chosen = try decode(json(
            mode: "process", backend: "process", available: true, schema: "older", tool: true, action: "none"
        ))
        XCTAssertEqual(chosen.kind, .processSelected)
    }

    func testExplicitEmbeddedIsDistinguishedFromAuto() throws {
        let present = try decode(json(mode: "embedded", backend: "embedded", available: true, schema: "current"))
        XCTAssertEqual(present.kind, .embeddedSelected)
        XCTAssertTrue(present.isExplicitMode)
        // No database yet: nothing is "in use".
        let absent = try decode(json(
            mode: "embedded", backend: "embedded", available: true, exists: "false", schema: "absent"
        ))
        XCTAssertEqual(absent.kind, .embeddedSelectedNoDatabase)
        let auto = try decode(json(backend: "embedded", available: true, schema: "current"))
        XCTAssertEqual(auto.kind, .embedded)
        XCTAssertFalse(auto.isExplicitMode)
    }

    func testExplicitProcessIsDistinguishedFromTheAutoFallback() throws {
        let chosen = try decode(json(
            mode: "process", backend: "process", available: true, exists: "false", schema: "absent", tool: true
        ))
        XCTAssertEqual(chosen.kind, .processSelected)
        // Even with a refused database, the explicit choice is what the user set.
        let chosenNewer = try decode(json(
            mode: "process", backend: "process", available: true, schema: "newer", error: "\"x\"", tool: true
        ))
        XCTAssertEqual(chosenNewer.kind, .processSelected)
        let fallback = try decode(json(
            backend: "process", available: true, exists: "false", schema: "absent", tool: true
        ))
        XCTAssertEqual(fallback.kind, .process)
        let missing = try decode(json(
            mode: "process", backend: "none", available: false, exists: "false", schema: "absent",
            reason: "\"symmemory not found on PATH\""
        ))
        XCTAssertEqual(missing.kind, .processMissing)
    }

    func testABuildWithoutTheEmbeddedBackendIsItsOwnState() throws {
        let off = try decode(json(
            backend: "none", available: false, compiled: false, exists: "null", schema: "not_compiled",
            reason: "\"symmemory not found on PATH\""
        ))
        XCTAssertEqual(off.kind, .notBuiltIn)
        let explicit = try decode(json(
            mode: "embedded", backend: "none", available: false, compiled: false, exists: "null",
            schema: "not_compiled", reason: "\"needs the embedded-memory feature\""
        ))
        XCTAssertEqual(explicit.kind, .notBuiltIn)
        let process = try decode(json(
            backend: "process", available: true, compiled: false, exists: "null", schema: "not_compiled", tool: true
        ))
        XCTAssertEqual(process.kind, .processOnly)
    }

    /// Every state the status can report maps to exactly one kind and each
    /// kind has a representative: the mapping below is the full list.
    func testEveryKindHasARepresentativeStatus() throws {
        let samples: [(MemoryStatus.Kind, String)] = [
            (.embedded, json(backend: "embedded", available: true, schema: "current", action: "none")),
            (.embeddedWillUpdate, json(backend: "embedded", available: true, schema: "older", action: "migrate_on_first_use")),
            (.embeddedSelected, json(mode: "embedded", backend: "embedded", available: true, schema: "current")),
            (.embeddedSelectedNoDatabase, json(mode: "embedded", backend: "embedded", available: true, exists: "false", schema: "absent")),
            (.process, json(backend: "process", available: true, exists: "false", schema: "absent", tool: true)),
            (.processOnly, json(backend: "process", available: true, compiled: false, exists: "null", schema: "not_compiled", tool: true)),
            (.processSelected, json(mode: "process", backend: "process", available: true, schema: "current", tool: true)),
            (.processNeedsUpdate, json(backend: "process", available: true, schema: "newer", error: "\"x\"", tool: true)),
            (.processUnreadable, json(backend: "process", available: true, schema: "unreadable", error: "\"x\"", tool: true)),
            (.processUnchecked, json(backend: "process", available: true, exists: "null", schema: "unchecked", error: "\"x\"", tool: true)),
            (.processUncheckedNotInspected, json(backend: "process", available: true, schema: "unchecked", error: "\"x\"", tool: true, check: "changed_during_check")),
            (.needsUpdate, json(backend: "none", available: false, schema: "newer", error: "\"x\"")),
            (.unreadable, json(backend: "none", available: false, schema: "unreadable", error: "\"x\"")),
            (.unchecked, json(backend: "none", available: false, exists: "null", schema: "unchecked", error: "\"x\"")),
            (.uncheckedNotInspected, json(backend: "none", available: false, schema: "unchecked", error: "\"x\"", check: "too_large")),
            (.unavailable, json(backend: "none", available: false, exists: "false", schema: "absent")),
            (.processMissing, json(mode: "process", backend: "none", available: false, exists: "false", schema: "absent")),
            (.notBuiltIn, json(backend: "none", available: false, compiled: false, exists: "null", schema: "not_compiled")),
        ]
        XCTAssertEqual(samples.count, MemoryStatus.Kind.allCases.count)
        XCTAssertEqual(Set(samples.map { "\($0.0)" }), Set(MemoryStatus.Kind.allCases.map { "\($0)" }))
        for (kind, sample) in samples {
            XCTAssertEqual(try decode(sample).kind, kind, sample)
        }
    }

    /// A build without the embedded backend reports no database and nulls.
    func testProcessOnlyBuildDecodesWithNullDatabaseFields() throws {
        let status = try decode("""
        {"mode":"auto","backend":"none","available":false,"embedded_compiled":false,
         "database_path":null,"database_exists":null,"schema_state":"not_compiled",
         "embedded_error":null,"process_tool":false,"reason":"symmemory not found on PATH"}
        """)
        XCTAssertFalse(status.embeddedCompiled)
        XCTAssertNil(status.databasePath)
        XCTAssertNil(status.databaseExists)
        XCTAssertEqual(status.kind, .notBuiltIn, "no embedded backend and no symmemory: not \"no memory yet\"")
    }

    func testUnknownFieldsAreIgnoredAndRequiredOnesAreEnforced() throws {
        let extra = try decode("""
        {"mode":"auto","backend":"embedded","available":true,"embedded_compiled":true,
         "database_path":null,"database_exists":null,"schema_state":"current",
         "embedded_error":null,"process_tool":false,"reason":null,"added_later":42}
        """)
        XCTAssertEqual(extra.kind, .embedded)
        XCTAssertThrowsError(try decode(#"{"mode":"auto"}"#), "backend and available are required")
    }

    func testStatusRoundTripsWithSnakeCaseKeys() throws {
        let status = MemoryStatus(
            mode: "auto", backend: "embedded", available: true, embeddedCompiled: true,
            databasePath: "/d.db", databaseExists: true, schemaState: "current", schemaCheck: "read",
            schemaAction: "none", processTool: false
        )
        let data = try JSONEncoder().encode(status)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["database_path"])
        XCTAssertNotNil(object["schema_state"])
        XCTAssertEqual(object["schema_action"] as? String, "none")
        XCTAssertEqual(object["schema_check"] as? String, "read")
        XCTAssertNil(object["schemaCheck"])
        XCTAssertNil(object["schemaAction"])
        XCTAssertNil(object["databasePath"])
        XCTAssertEqual(try JSONDecoder().decode(MemoryStatus.self, from: data), status)
    }

    /// The core asks for the JSON form through the shared runner; an older
    /// symdesk that lacks the command fails the call (callers show "unknown").
    @MainActor
    func testCoreRunsMemoryStatusThroughTheTransport() async throws {
        let previousTransport = DeskCore.shared.transport
        let previousVault = DeskCore.shared.vaultPath
        defer {
            DeskCore.shared.transport = previousTransport
            DeskCore.shared.vaultPath = previousVault
        }
        let transport = MemoryStatusTransport()
        DeskCore.shared.transport = transport
        DeskCore.shared.vaultPath = "/tmp/vault"
        transport.response = Data("""
        {"mode":"auto","backend":"none","available":false,"embedded_compiled":true,
         "database_path":"/d.db","database_exists":false,"schema_state":"absent",
         "embedded_error":null,"process_tool":false,"reason":"symmemory not found on PATH"}
        """.utf8)

        let status = try await DeskCore.shared.memoryStatus()
        XCTAssertEqual(status.kind, .unavailable)
        XCTAssertEqual(transport.lastArguments, ["memory", "status", "--json", "--vault", "/tmp/vault"])

        transport.exitCode = 1
        transport.stderr = Data(#"unknown command "memory" for "symdesk""#.utf8)
        do {
            _ = try await DeskCore.shared.memoryStatus()
            XCTFail("an older symdesk without the command must fail the call")
        } catch {
            // expected: the Discover card then reads "could not be read"
        }
    }

    /// The companion-tools list no longer offers the archived symmemory tap;
    /// the doctor payload still carries the key (a recorded contract).
    func testManagedToolsDoNotOfferTheArchivedSymmemoryTap() {
        let managed = DoctorReport.ToolAvailability.managedTools
        XCTAssertFalse(managed.contains { $0.id == "symmemory" })
        XCTAssertFalse(managed.contains { $0.tap.contains("symmemory") })
        XCTAssertFalse(managed.isEmpty)
        let report = DoctorReport.ToolAvailability(symmemory: "ok")
        XCTAssertTrue(report.isAvailable("symmemory"))
    }
}

private final class MemoryStatusTransport: DeskTransport, @unchecked Sendable {
    var response = Data("{}".utf8)
    var exitCode: Int32 = 0
    var stderr = Data()
    private(set) var lastArguments: [String] = []

    func command(arguments: [String], stdin: String) async throws -> Data {
        lastArguments = arguments
        guard exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: exitCode, fullStderr: String(decoding: stderr, as: UTF8.self))
        }
        return response
    }

    func commandResult(arguments: [String]) async throws -> CLIResult {
        lastArguments = arguments
        return CLIResult(stdout: response, stderr: stderr, exitCode: exitCode)
    }

    func commandStream(arguments: [String], stdin: String) -> AsyncThrowingStream<String, Error> {
        lastArguments = arguments
        return AsyncThrowingStream { $0.finish() }
    }

    func fileContent(path: String) async throws -> String { "" }
    func saveFile(path: String, content: String) async throws {}
    func ingestFile(_ fileURL: URL, vaultArgs: [String]) async throws -> String { "" }
    func ingestJobs(vaultArgs: [String]) async throws -> [IngestJob] { [] }
    func ingestRetry(jobID: String, vaultArgs: [String]) async throws {}
}
