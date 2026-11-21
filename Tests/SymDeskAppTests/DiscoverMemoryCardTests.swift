import XCTest
import SymDeskCore
@testable import SymDesk

/// The Discover memory card (plan P4): one view state per memory status, and
/// nothing that points at the archived `symmemory` repository or Homebrew tap.
final class DiscoverMemoryCardTests: XCTestCase {
    private func status(
        backend: String, available: Bool, schema: String = "absent", processTool: Bool = false
    ) -> MemoryStatus {
        MemoryStatus(
            mode: "auto", backend: backend, available: available, embeddedCompiled: true,
            databasePath: "/d/default.db", databaseExists: schema != "absent", schemaState: schema,
            processTool: processTool
        )
    }

    private func isNoop(_ action: DiscoverCard.CardAction) -> Bool {
        if case .noop = action { return true }
        return false
    }

    func testEmbeddedMemoryIsBuiltInAndNeedsNothing() {
        let card = DiscoverCardCatalog.memoryCard(for: status(backend: "embedded", available: true, schema: "current"))
        XCTAssertEqual(card.id, "memory")
        XCTAssertEqual(card.actionLabel, "Built in")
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
        XCTAssertEqual(card.actionLabel, "Needs update")
        XCTAssertTrue(isNoop(card.action))
    }

    /// A symdesk without `memory status` (or a failed call) is "unknown", not
    /// a claim that memory is missing.
    func testUnreadStatusIsUnknown() {
        let card = DiscoverCardCatalog.memoryCard(for: nil)
        XCTAssertEqual(card.actionLabel, "Unknown")
        XCTAssertTrue(isNoop(card.action))
    }

    func testNoCardOrActionPointsAtTheArchivedSymmemoryRepositoryOrTap() {
        let statuses: [MemoryStatus?] = [
            nil,
            status(backend: "embedded", available: true, schema: "current"),
            status(backend: "process", available: true, processTool: true),
            status(backend: "none", available: false),
            status(backend: "none", available: false, schema: "newer"),
        ]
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
