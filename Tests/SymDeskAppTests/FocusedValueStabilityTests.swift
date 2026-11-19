import SwiftUI
import XCTest

@testable import SymDesk

/// The values the window and the pages publish as focused scene values must
/// compare equal when only their closures are new. SwiftUI compares them on
/// every evaluation, and a changed one re-evaluates the whole `App` body: a
/// custom `Binding(get:set:)` or a fresh closure made every evaluation look
/// like a change and pinned the main thread at 100 % CPU (A2.3 fix).
final class FocusedValueStabilityTests: XCTestCase {
    func testAnAreaNavigationWithNewClosuresButTheSameDataIsEqual() {
        let a = AreaNavigation(visibleAreas: [.workspace, .agents], selected: .agents, select: { _ in })
        var picked: [DeskArea] = []
        let b = AreaNavigation(
            visibleAreas: [.workspace, .agents], selected: .agents, select: { picked.append($0) })
        XCTAssertEqual(a, b)
        XCTAssertTrue(picked.isEmpty)
    }

    func testAnAreaNavigationDiffersByAreasAndSelection() {
        let base = AreaNavigation(visibleAreas: [.workspace, .agents], selected: .agents, select: { _ in })
        XCTAssertNotEqual(
            base, AreaNavigation(visibleAreas: [.workspace, .agents], selected: .workspace, select: { _ in }))
        XCTAssertNotEqual(
            base, AreaNavigation(visibleAreas: [.workspace], selected: .agents, select: { _ in }))
    }

    func testASelectionWithANewClosureButTheSameValueIsEqual() {
        let a = FocusedSelection(selected: DeskDestination.overview, select: { _ in })
        let b = FocusedSelection(selected: DeskDestination.overview, select: { _ in _ = 1 })
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, FocusedSelection(selected: DeskDestination.notes, select: { _ in }))
        XCTAssertEqual(
            FocusedSelection(selected: AgentsDestination.memory, select: { _ in }),
            FocusedSelection(selected: AgentsDestination.memory, select: { _ in _ = 1 }))
    }

    func testTheBindingOfASelectionReadsTheValueAndWritesThroughSelect() {
        var picked: [DeskDestination] = []
        let selection = FocusedSelection(selected: DeskDestination.overview, select: { picked.append($0) })
        let binding = selection.binding
        XCTAssertEqual(binding.wrappedValue, .overview)
        binding.wrappedValue = .notes
        XCTAssertEqual(picked, [.notes])
    }

    func testAPageActionIsEqualByTitleAndStateNotByClosure() {
        let a = PageAction("Refresh", perform: {})
        let b = PageAction("Refresh", perform: { _ = 1 })
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, PageAction("Refresh", isEnabled: false, perform: {}))
        XCTAssertNotEqual(a, PageAction("New Memory", perform: {}))
    }
}
