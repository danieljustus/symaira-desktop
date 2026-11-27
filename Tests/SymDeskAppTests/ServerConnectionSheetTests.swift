import Foundation
import XCTest
@testable import SymDesk
@testable import SymDeskCore

/// N2: the persisted keychain re-entry hint is read by the Connect-sheet UI,
/// not only written by the migration. The test uses an isolated defaults suite.
@MainActor
final class ServerConnectionSheetTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "symaira.sheet.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        TestPreferenceCleanup.removePlist(domain: suiteName)
        super.tearDown()
    }

    private func sourceRoot() throws -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // SymDeskAppTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // worktree root
    }

    /// A headless NSHostingView does not materialise SwiftUI Text into
    /// AppKit subviews, so rendering is verified by reading the shipped view
    /// source; the value passed into the view is asserted at runtime.
    func testConnectSheetReadsAndRendersThePersistedReentryHint() throws {
        defaults.set(ServerTokenMigration.reentryHint, forKey: ServerConnectionConfig.reentryHintKey)

        let sheet = ServerConnectionSheet(connect: { _, _ in }, defaults: defaults)
        XCTAssertTrue(sheet.reentryHint?.contains("Enter it again") == true)

        let source = try String(contentsOf: try sourceRoot()
            .appendingPathComponent("Sources/SymDeskApp/UI/OnboardingView.swift"), encoding: .utf8)
        let sheetStart = try XCTUnwrap(source.range(of: "struct ServerConnectionSheet")?.lowerBound)
        let sheetSource = String(source[sheetStart...])
        XCTAssertTrue(sheetSource.contains("Text(hint)"),
                      "the Connect sheet must render the hint it reads")
    }

    func testConnectSheetHasNoHintAfterASuccessfulCopy() {
        defaults.removeObject(forKey: ServerConnectionConfig.reentryHintKey)
        let sheet = ServerConnectionSheet(connect: { _, _ in }, defaults: defaults)
        XCTAssertNil(sheet.reentryHint)
    }
}
