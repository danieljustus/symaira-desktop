import SymairaTheme
import XCTest

@testable import SymDesk

/// The Overview must not leave its state on the topography model that the
/// Workspace dashboard shares (A2.3 review I2).
@MainActor
final class OverviewTopographyTests: XCTestCase {
    func testTheStateFollowsLoadingErrorAndInitialization() {
        func state(_ loading: Bool = false, _ initializing: Bool = false, _ error: Bool = false, _ needs: Bool = false)
            -> SymairaTopoState
        {
            OverviewTopography.state(
                isLoading: loading, isInitializing: initializing, hasError: error, needsInitialization: needs)
        }
        XCTAssertEqual(state(), .idle)
        XCTAssertEqual(state(true), .thinking)
        XCTAssertEqual(state(false, true), .thinking)
        XCTAssertEqual(state(true, false, true), .thinking, "loading wins over an old error")
        XCTAssertEqual(state(false, false, true), .problem)
        XCTAssertEqual(state(false, false, false, true), .input)
    }

    func testLeavingHandsTheSharedModelBackAsIdle() {
        for left in [SymairaTopoState.thinking, .problem, .input] {
            let model = SymairaTopoModel()
            model.state = left
            OverviewTopography.release(model)
            XCTAssertEqual(model.state, .idle, "left as \(left)")
        }
        OverviewTopography.release(nil)  // outside the shell there is no model: nothing to do
    }

    func testTheOverviewAndTheUnreachableStateRelease() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/SymDeskApp/Agents", directoryHint: .isDirectory)
        let overview = try String(
            contentsOf: root.appending(path: "Pages/Overview/OverviewPage.swift"), encoding: .utf8)
        XCTAssertTrue(overview.contains(".onDisappear { OverviewTopography.release(topography) }"))
        let area = try String(contentsOf: root.appending(path: "AgentsArea.swift"), encoding: .utf8)
        XCTAssertTrue(area.contains("OverviewTopography.release(topography)"))
    }
}
