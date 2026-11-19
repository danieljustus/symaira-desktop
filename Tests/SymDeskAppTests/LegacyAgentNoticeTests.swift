import XCTest

@testable import SymDesk

/// When the old Meet agent is still around: the decision, with the bundle lookup injected.
final class LegacyAgentNoticeTests: XCTestCase {
    func testDecisionTable() {
        struct Row {
            let installed: Bool
            let running: Bool
            let dismissed: Bool
            let notice: LegacyAgent.Notice?
        }
        let table = [
            Row(installed: false, running: false, dismissed: false, notice: nil),
            Row(installed: false, running: false, dismissed: true, notice: nil),
            Row(installed: true, running: false, dismissed: false, notice: .installed),
            Row(installed: true, running: false, dismissed: true, notice: nil),
            // A running agent is a live conflict: shown again after a dismissal.
            Row(installed: true, running: true, dismissed: false, notice: .running),
            Row(installed: true, running: true, dismissed: true, notice: .running),
            Row(installed: false, running: true, dismissed: false, notice: .running),
        ]
        for row in table {
            XCTAssertEqual(
                LegacyAgent.notice(
                    installed: row.installed, running: row.running, dismissed: row.dismissed),
                row.notice, "installed=\(row.installed) running=\(row.running) dismissed=\(row.dismissed)")
        }
    }

    @MainActor
    func testTheLookupUsesTheAgentsBundleIdentifier() {
        var asked: [String] = []
        var askedRunning: [String] = []
        let facts = LegacyAgent.currentFacts(
            lookupURL: { id in
                asked.append(id)
                return URL(fileURLWithPath: "/Applications/Symaira Meet.app")
            },
            isRunning: { id in
                askedRunning.append(id)
                return false
            })
        XCTAssertEqual(asked, ["dev.symaira.symmeet.agent"])
        XCTAssertEqual(askedRunning, ["dev.symaira.symmeet.agent"])
        XCTAssertEqual(LegacyAgent.notice(facts: facts, dismissed: false), .installed)
        XCTAssertNil(LegacyAgent.notice(facts: facts, dismissed: true))
    }

    @MainActor
    func testNothingFoundMeansNoNotice() {
        let facts = LegacyAgent.currentFacts(lookupURL: { _ in nil }, isRunning: { _ in false })
        XCTAssertNil(LegacyAgent.notice(facts: facts, dismissed: false))
    }

    /// An agent that runs from outside the Launch Services database still counts as installed.
    @MainActor
    func testARunningAgentWithoutAnInstalledLocationStillWarns() {
        let facts = LegacyAgent.currentFacts(lookupURL: { _ in nil }, isRunning: { _ in true })
        XCTAssertEqual(LegacyAgent.notice(facts: facts, dismissed: true), .running)
    }

    func testTheMessagesSayWhatChangedAndPromiseNoAction() {
        for notice in [LegacyAgent.Notice.installed, .running] {
            let text = LegacyAgent.message(for: notice)
            XCTAssertTrue(text.contains("Recording and dictation are now part of Symaira Desktop"), text)
            XCTAssertTrue(text.contains("Quit and remove Symaira Meet"), text)
            XCTAssertTrue(text.contains("granted again"), text)
            for permission in ["Microphone", "Screen Recording", "Accessibility"] {
                XCTAssertTrue(text.contains(permission), "\(permission): \(text)")
            }
            XCTAssertTrue(text.contains("Nothing was changed or deleted"), text)
            XCTAssertFalse(LegacyAgent.title(for: notice).isEmpty)
        }
        XCTAssertTrue(LegacyAgent.message(for: .running).contains("is running right now"))
    }

    func testThePrivacyPanesAreTheThreePermissionsOfTheNewIdentity() {
        XCTAssertEqual(
            LegacyAgent.PrivacyPane.allCases.map(\.rawValue),
            ["Privacy_Microphone", "Privacy_ScreenCapture", "Privacy_Accessibility"])
        for pane in LegacyAgent.PrivacyPane.allCases {
            XCTAssertEqual(
                pane.url?.absoluteString,
                "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)")
        }
    }
}
