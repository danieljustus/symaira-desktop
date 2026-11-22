import XCTest
import SymDeskCore
@testable import SymDesk

/// The Discover memory card (plan P4): one view state per memory status, and
/// nothing that points at the archived `symmemory` repository or Homebrew tap.
final class DiscoverMemoryCardTests: XCTestCase {
    private func status(
        backend: String, available: Bool, schema: String = "absent", processTool: Bool = false,
        mode: String = "auto", compiled: Bool = true, error: String? = nil, action: String? = nil,
        check: String? = nil
    ) -> MemoryStatus {
        MemoryStatus(
            mode: mode, backend: backend, available: available, embeddedCompiled: compiled,
            databasePath: compiled ? "/d/default.db" : nil,
            databaseExists: compiled ? (schema == "unchecked" ? nil : schema != "absent") : nil,
            schemaState: compiled ? schema : "not_compiled",
            schemaCheck: check,
            schemaAction: action,
            embeddedError: error, processTool: processTool
        )
    }

    /// One status per `MemoryStatus.Kind`, in the order of the enum.
    private var statusPerKind: [(MemoryStatus.Kind, MemoryStatus)] {
        [
            (.embedded, status(backend: "embedded", available: true, schema: "current")),
            (.embeddedWillUpdate, status(backend: "embedded", available: true, schema: "older", action: "migrate_on_first_use")),
            (.embeddedSelected, status(backend: "embedded", available: true, schema: "current", mode: "embedded")),
            (.embeddedSelectedNoDatabase, status(backend: "embedded", available: true, mode: "embedded")),
            (.process, status(backend: "process", available: true, processTool: true)),
            (.processOnly, status(backend: "process", available: true, processTool: true, compiled: false)),
            (.processSelected, status(backend: "process", available: true, processTool: true, mode: "process")),
            (.processNeedsUpdate, status(backend: "process", available: true, schema: "newer", processTool: true, error: "newer")),
            (.processUnreadable, status(backend: "process", available: true, schema: "unreadable", processTool: true, error: "x")),
            (.processUnchecked, status(backend: "process", available: true, schema: "unchecked", processTool: true, error: "x")),
            (.processUncheckedNotInspected, status(backend: "process", available: true, schema: "unchecked", processTool: true, error: "x", check: "changed_during_check")),
            (.needsUpdate, status(backend: "none", available: false, schema: "newer", error: "newer")),
            (.unreadable, status(backend: "none", available: false, schema: "unreadable", error: "x")),
            (.unchecked, status(backend: "none", available: false, schema: "unchecked", error: "x")),
            (.uncheckedNotInspected, status(backend: "none", available: false, schema: "unchecked", error: "x", check: "too_large")),
            (.unavailable, status(backend: "none", available: false)),
            (.processMissing, status(backend: "none", available: false, mode: "process")),
            (.notBuiltIn, status(backend: "none", available: false, compiled: false)),
        ]
    }

    private func isNoop(_ action: DiscoverCard.CardAction) -> Bool {
        if case .noop = action { return true }
        return false
    }

    func testEmbeddedMemoryIsBuiltInAndNeedsNothing() {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "embedded", available: true, schema: "current"))
        XCTAssertEqual(card.id, "memory")
        XCTAssertEqual(card.actionLabel, "Built In")
        XCTAssertTrue(isNoop(card.action))
        XCTAssertTrue(card.description.contains("built into SymDesk"))
    }

    func testProcessFallbackIsReportedAsActive() {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "process", available: true, processTool: true))
        XCTAssertEqual(card.actionLabel, "Active")
        XCTAssertTrue(isNoop(card.action))
    }

    /// Desktop without Brain: the card says so and links Brain, not symmemory.
    func testUnavailableMemoryLinksToBrainAndNotToTheArchivedRepository() throws {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "none", available: false))
        XCTAssertEqual(card.actionLabel, "About Brain")
        guard case .openDocs(let url) = card.action else {
            return XCTFail("expected a docs link, got \(card.action)")
        }
        XCTAssertEqual(url.absoluteString, "https://github.com/danieljustus/symaira-brain")
        XCTAssertTrue(card.description.contains("Everything else works without it"))
    }

    func testNewerBrainSchemaAsksForAnUpdate() {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "none", available: false, schema: "newer"))
        XCTAssertEqual(card.actionLabel, "Needs Update")
        XCTAssertTrue(isNoop(card.action))
    }

    // MARK: one card per state (P4 review I-2)

    func testEveryKindMapsToACardAndTheListCoversEveryKind() {
        XCTAssertEqual(statusPerKind.count, MemoryStatus.Kind.allCases.count)
        XCTAssertEqual(Set(statusPerKind.map { "\($0.0)" }), Set(MemoryStatus.Kind.allCases.map { "\($0)" }))
        for (kind, memory) in statusPerKind {
            XCTAssertEqual(memory.kind, kind)
            let card = DiscoverCardCatalog.memoryCard(for: memory)
            XCTAssertEqual(card.id, "memory")
            XCTAssertFalse(card.description.isEmpty, "\(kind)")
            XCTAssertFalse(card.actionLabel.isEmpty, "\(kind)")
        }
    }

    /// No two states share the same words: a newer database must not read as
    /// "no memory yet", an unreadable one must not read as "built in".
    func testEveryStateHasItsOwnWords() {
        let descriptions = statusPerKind.map { DiscoverCardCatalog.memoryCard(for: $0.1).description }
        XCTAssertEqual(Set(descriptions).count, descriptions.count, "each state has a distinct description")
    }

    /// An older Brain database that the first memory command updates: the card
    /// says what will happen and that nothing is needed (COPY-5), and does not
    /// look like an error or ask for an action.
    func testAnOlderBrainDatabaseSaysItIsUpdatedOnFirstUse() {
        let card = DiscoverCardCatalog.memoryCard(for: status(
            backend: "embedded", available: true, schema: "older", action: "migrate_on_first_use"
        ))
        XCTAssertEqual(card.actionLabel, "Updates on First Use")
        XCTAssertTrue(isNoop(card.action))
        XCTAssertTrue(card.description.contains("updates it the first time memory is used"))
        XCTAssertTrue(card.description.contains("Nothing to do"))
        XCTAssertFalse(card.description.contains("could not"), "this is not an error")
    }

    func testNewerSchemaWithAProcessToolDoesNotPromiseATakeover() {
        let card = DiscoverCardCatalog.memoryCard(for: status(
            backend: "process", available: true, schema: "newer", processTool: true, error: "newer"
        ))
        XCTAssertEqual(card.actionLabel, "Needs Update")
        XCTAssertTrue(card.description.contains("Update SymDesk"))
        XCTAssertFalse(card.description.contains("takes over once Brain has created"))
    }

    func testUnreadableAndUncheckedNameTheNextStepAndOfferTheStatusCommand() {
        for schema in ["unreadable", "unchecked"] {
            for (backend, available, tool) in [("none", false, false), ("process", true, true)] {
                let card = DiscoverCardCatalog.memoryCard(for: status(
                    backend: backend, available: available, schema: schema, processTool: tool, error: "x"
                ))
                XCTAssertEqual(card.actionLabel, "Copy Status Command", "\(schema) \(backend)")
                guard case .copyCommand(let command) = card.action else {
                    return XCTFail("expected the status command, got \(card.action)")
                }
                XCTAssertEqual(command, "symdesk memory status")
                XCTAssertTrue(card.description.contains("symdesk memory status"), schema)
                XCTAssertFalse(card.description.contains("No memory yet"), schema)
                XCTAssertFalse(card.description.contains("About Brain"), schema)
            }
        }
    }

    /// P4-fix5 R3-I-3: a database that could not be inspected without changing
    /// anything (too large, busy, no room for the temporary copy) is not a
    /// permission problem. The copy names that cause and the next step, says a
    /// real memory command may still open it, and does not tell the user to
    /// check that the folder is readable. Real permission failures keep their
    /// own copy.
    func testAConservativeUncheckedStateIsNotBlamedOnPermissions() {
        for check in ["too_large", "changed_during_check", "copy_unreadable"] {
            for (backend, available, tool) in [("none", false, false), ("process", true, true)] {
                let memory = status(
                    backend: backend, available: available, schema: "unchecked", processTool: tool,
                    error: "x", check: check
                )
                let card = DiscoverCardCatalog.memoryCard(for: memory)
                let label = "\(check) \(backend)"
                XCTAssertTrue(card.description.contains("without changing anything"), label)
                XCTAssertTrue(card.description.contains("A real memory command may still open it"), label)
                XCTAssertTrue(card.description.contains("Try again in a moment"), label)
                XCTAssertFalse(card.description.contains("readable"), label)
                XCTAssertFalse(card.description.contains("permissions"), label)
                XCTAssertEqual(card.actionLabel, "Copy Status Command", label)
                guard case .copyCommand(let command) = card.action else {
                    return XCTFail("expected the status command, got \(card.action)")
                }
                XCTAssertEqual(command, "symdesk memory status", label)
            }
        }
        // The permission variants stay as they were, whatever `schema_check` they carry.
        for check in [nil, "not_readable"] as [String?] {
            let card = DiscoverCardCatalog.memoryCard(for: status(
                backend: "none", available: false, schema: "unchecked", error: "x", check: check
            ))
            XCTAssertTrue(card.description.contains("Check that its folder is readable"), "\(String(describing: check))")
            XCTAssertFalse(card.description.contains("without changing anything"), "\(String(describing: check))")
        }
        let unreadable = DiscoverCardCatalog.memoryCard(for: status(
            backend: "none", available: false, schema: "unreadable", error: "x", check: "not_readable"
        ))
        XCTAssertTrue(unreadable.description.contains("Check the permissions"))
    }

    func testAnOpenFailureOnAReadableSchemaIsNotNoMemoryYet() {
        let card = DiscoverCardCatalog.memoryCard(for: status(
            backend: "none", available: false, schema: "older", error: "failed to open memory database"
        ))
        XCTAssertEqual(card.actionLabel, "Copy Status Command")
        XCTAssertFalse(card.description.contains("No memory yet"))
    }

    func testExplicitModesNameTheVariableAndTheWayBack() {
        let embedded = DiscoverCardCatalog.memoryCard(for: status(
            backend: "embedded", available: true, schema: "current", mode: "embedded"
        ))
        XCTAssertTrue(embedded.description.contains("SYMDESK_MEMORY is set to embedded"))
        let noDatabase = DiscoverCardCatalog.memoryCard(for: status(backend: "embedded", available: true, mode: "embedded"))
        XCTAssertEqual(noDatabase.actionLabel, "Not Created Yet")
        XCTAssertFalse(noDatabase.description.contains("is in use"), "no database is in use")
        let process = DiscoverCardCatalog.memoryCard(for: status(
            backend: "process", available: true, processTool: true, mode: "process"
        ))
        XCTAssertTrue(process.description.contains("SYMDESK_MEMORY is set to process"))
        XCTAssertFalse(process.description.contains("takes over once"), "explicit process never takes over")
        let missing = DiscoverCardCatalog.memoryCard(for: status(backend: "none", available: false, mode: "process"))
        XCTAssertEqual(missing.actionLabel, "Not Found")
        XCTAssertTrue(missing.description.contains("unset SYMDESK_MEMORY"))
    }

    func testABuildWithoutBrainMemoryIsStatedAsSuch() {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "none", available: false, compiled: false))
        XCTAssertEqual(card.actionLabel, "Not Built In")
        let process = DiscoverCardCatalog.memoryCard(for: status(
            backend: "process", available: true, processTool: true, compiled: false
        ))
        XCTAssertFalse(process.description.contains("takes over once"), "this build has nothing to take over")
    }

    /// A symdesk without `memory status` (or a failed call) is "unknown", not
    /// a claim that memory is missing.
    func testUnreadStatusIsUnknown() {
        let card = DiscoverCardCatalog.memoryCard(for: nil)
        XCTAssertEqual(card.actionLabel, "Unknown")
        XCTAssertTrue(isNoop(card.action))
    }

    func testNoCardOrActionPointsAtTheArchivedSymmemoryRepositoryOrTap() {
        let statuses: [MemoryStatus?] = [nil] + statusPerKind.map { $0.1 }
        for memory in statuses {
            for report in [nil, DoctorReport(overall: "ok")] {
                for card in DiscoverCardCatalog.allCards(doctorReport: report, memoryStatus: memory) {
                    if case .openDocs(let url) = card.action {
                        XCTAssertFalse(url.absoluteString.contains("symaira-memory"), card.id)
                        XCTAssertFalse(url.absoluteString.contains("symmemory"), card.id)
                    }
                    XCTAssertFalse(card.description.contains("brew install"), card.id)
                }
            }
        }
    }

    /// The memory card no longer depends on the doctor report, and its id is
    /// unique so the explored-state bookkeeping keeps working.
    func testMemoryCardIsPresentOnceWithAndWithoutADoctorReport() {
        let memory = status(backend: "embedded", available: true, schema: "current")
        for report in [nil, DoctorReport(overall: "ok")] {
            let cards = DiscoverCardCatalog.allCards(doctorReport: report, memoryStatus: memory)
            XCTAssertEqual(cards.filter { $0.id == "memory" }.count, 1)
            XCTAssertEqual(Set(cards.map(\.id)).count, cards.count, "card ids are unique")
            XCTAssertFalse(cards.contains { $0.id == "compose-symmemory" })
        }
    }
}
