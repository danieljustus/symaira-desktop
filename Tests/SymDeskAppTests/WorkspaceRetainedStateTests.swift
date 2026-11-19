import AppKit
import SwiftUI
import XCTest

@testable import SymDesk

/// Workspace page state that survives a switch to another area (module plan
/// A2.3, the remount follow-up of A2.2). The Workspace content is unmounted
/// while Agents is shown; `@RetainedState` keeps the values that matter in the
/// window's `WorkspaceRetainedState`, so a page that comes back finds them.
@MainActor
final class WorkspaceRetainedStateTests: XCTestCase {
    func testTheStoreKeepsTypedValuesPerKeyAndResets() {
        let store = WorkspaceRetainedState()
        XCTAssertNil(store.value("docs.searchText", as: String.self))
        store.set("invoice", for: "docs.searchText")
        store.set(true, for: "docs.sortByASN")
        XCTAssertEqual(store.value("docs.searchText", as: String.self), "invoice")
        XCTAssertEqual(store.value("docs.sortByASN", as: Bool.self), true)
        XCTAssertNil(store.value("docs.searchText", as: Int.self), "a value of another type is not returned")
        XCTAssertEqual(store.keys, ["docs.searchText", "docs.sortByASN"])
        store.reset()
        XCTAssertTrue(store.keys.isEmpty)
    }

    /// What a page reads and writes while mounted, captured from its body.
    private final class Box {
        var text: Binding<String>?
        var zoom: Binding<CGFloat>?
        var selection: Binding<String?>?
    }

    private struct Page: View {
        let box: Box
        @RetainedState("test.text") private var text = "default"
        @RetainedState("test.zoom") private var zoom: CGFloat = 1
        @RetainedState("test.selection") private var selection: String? = nil

        var body: some View {
            box.text = $text
            box.zoom = $zoom
            box.selection = $selection
            return Text(text)
        }
    }

    private func mount(_ box: Box, store: WorkspaceRetainedState?) -> NSHostingView<AnyView> {
        let page = AnyView(Page(box: box).environment(\.workspaceRetainedState, store))
        let host = NSHostingView(rootView: page)
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// The page is unmounted (area switch) and mounted again: the second
    /// instance starts from what the first one left in the store.
    func testAValueSurvivesTheViewBeingMountedAgain() {
        let store = WorkspaceRetainedState()
        let first = Box()
        var host: NSHostingView<AnyView>? = mount(first, store: store)
        XCTAssertEqual(first.text?.wrappedValue, "default")
        first.text?.wrappedValue = "tax 2026"
        first.zoom?.wrappedValue = 1.5
        first.selection?.wrappedValue = "notebook-7"
        host = nil  // the Workspace is gone while Agents is shown
        _ = host

        let second = Box()
        _ = mount(second, store: store)
        XCTAssertEqual(second.text?.wrappedValue, "tax 2026")
        XCTAssertEqual(second.zoom?.wrappedValue, 1.5)
        XCTAssertEqual(second.selection?.wrappedValue, "notebook-7")
    }

    func testWithoutAStoreItBehavesLikePlainState() {
        let first = Box()
        _ = mount(first, store: nil)
        first.text?.wrappedValue = "kept only while mounted"
        let second = Box()
        _ = mount(second, store: nil)
        XCTAssertEqual(second.text?.wrappedValue, "default")
    }

    func testAVaultSwitchStartsFromDefaults() {
        let store = WorkspaceRetainedState()
        let first = Box()
        _ = mount(first, store: store)
        first.text?.wrappedValue = "old vault search"
        store.reset()  // `ContentViewModel.reloadAfterVaultSwitch`
        let second = Box()
        _ = mount(second, store: store)
        XCTAssertEqual(second.text?.wrappedValue, "default")
    }

    /// The pages that matter use the wrapper, under the keys the store resets.
    func testTheWorkspacePagesThatKeepStateUseTheWrapper() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/SymDeskApp/UI", directoryHint: .isDirectory)
        let expected: [(String, [String])] = [
            ("DocumentGridView.swift", ["docs.searchText", "docs.sortByASN", "docs.activeFilters"]),
            ("GraphView.swift", ["graph.filterText", "graph.zoomScale", "graph.panOffset"]),
            ("HistoryView.swift", ["history.searchText"]),
            ("NotebookWorkspaceView.swift", ["notebooks.selectedID"]),
        ]
        for (file, keys) in expected {
            let text = try String(contentsOf: root.appending(path: file), encoding: .utf8)
            for key in keys {
                XCTAssertTrue(text.contains("@RetainedState(\"\(key)\")"), "\(file) does not retain \(key)")
            }
        }
        // The model owns the store and resets it with the vault.
        let model = try String(
            contentsOf: root.deletingLastPathComponent().appending(path: "Models/ContentViewModel.swift"),
            encoding: .utf8)
        XCTAssertTrue(model.contains("let retainedState = WorkspaceRetainedState()"))
        XCTAssertTrue(model.contains("retainedState.reset()"))
    }
}
