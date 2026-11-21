import XCTest
@testable import SymDeskCore
import SymairaCLIRunner
import SymairaToolKit

/// `symdesk memory status --json` (plan P4): decoding of every state the CLI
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
        // A usable fallback beats the refusal: the card shows what works.
        let withTool = try decode("""
        {"mode":"auto","backend":"process","available":true,"embedded_compiled":true,
         "database_path":"/d/default.db","database_exists":true,"schema_state":"newer",
         "embedded_error":"newer symbrain","process_tool":true,"reason":null}
        """)
        XCTAssertEqual(withTool.kind, .process)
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
        XCTAssertEqual(status.kind, .unavailable)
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
            databasePath: "/d.db", databaseExists: true, schemaState: "current", processTool: false
        )
        let data = try JSONEncoder().encode(status)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["database_path"])
        XCTAssertNotNil(object["schema_state"])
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
