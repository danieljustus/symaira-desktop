import SymBrainCore
import SymairaTheme
import XCTest
@testable import SymDesk

/// The Credentials area is the Desktop home of the Brain app's Credentials
/// page (parity M19–M28). These tests keep its shell decisions and its
/// single-page host in place without launching a window or a `symvault`
/// process.
@MainActor
final class CredentialsAreaShellTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "credentials-area-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    func testAreaDescriptorAndKey() {
        XCTAssertEqual(DeskArea.allCases.map(\.rawValue), ["workspace", "agents", "credentials"])
        XCTAssertEqual(DeskArea.credentials.title, "Credentials")
        XCTAssertEqual(DeskArea.credentials.icon, .productVault)
        XCTAssertEqual(DeskArea.storageKey, "desk.area")
        XCTAssertEqual(CredentialsPreferenceKey.areaMode, "credentials.areaMode")
        XCTAssertEqual(CredentialsAreaMode.allCases.map(\.title), ["Automatic", "Always Show", "Hide"])
        XCTAssertEqual(CredentialsAreaMode.stored(in: makeDefaults()), .automatic)
    }

    func testVisibilityTableIncludingHysteresis() {
        let table: [(CredentialsAreaMode, Bool, Bool, Bool, Bool)] = [
            (.automatic, false, false, false, false),
            (.automatic, true, false, false, true),
            (.automatic, false, true, true, true),
            (.automatic, false, false, true, false),
            (.on, false, false, false, true),
            (.off, true, true, true, false),
        ]
        for (mode, detected, inside, wasVisible, expected) in table {
            XCTAssertEqual(
                AreaVisibility.credentialsVisible(
                    mode: mode, detected: detected, inside: inside, wasVisible: wasVisible),
                expected, "\(mode) detected=\(detected) inside=\(inside) was=\(wasVisible)")
        }
    }

    /// Detection is a file check behind an injected closure: no process is
    /// started and a refresh changes only the result it reads.
    func testDetectionIsAnInjectedFileCheck() {
        let defaults = makeDefaults()
        var installed = false
        let state = CredentialsAreaState(defaults: defaults) { installed }
        XCTAssertFalse(state.detected)
        XCTAssertFalse(state.isVisible())
        installed = true
        state.refresh()
        XCTAssertTrue(state.detected)
        XCTAssertTrue(state.isVisible())
        defaults.set("off", forKey: CredentialsPreferenceKey.areaMode)
        XCTAssertFalse(state.isVisible())
    }

    /// A vault service is enough to show Credentials without a document vault
    /// or a ready `symdesk` core (decision D3).
    func testCredentialsNeverWaitsForTheWorkspace() {
        for vault in [true, false] {
            for core in [true, false] {
                XCTAssertEqual(
                    ShellGate.content(area: .credentials, vaultConfigured: vault, coreReady: core),
                    .credentials)
            }
        }
        let shell = AreaShell(
            agentsVisible: false, credentialsVisible: true, storedArea: "credentials",
            vaultConfigured: false, coreReady: false)
        XCTAssertEqual(shell.visibleAreas, [.workspace, .credentials])
        XCTAssertEqual(shell.area, .credentials)
        XCTAssertEqual(shell.gate, .credentials)
        XCTAssertTrue(shell.usesSharedShell)
        XCTAssertTrue(ShellGate.mountsShell(vaultConfigured: false, agentsVisible: false, credentialsVisible: true))
        XCTAssertFalse(shell.acceptsFileDrop, "a file dropped on Credentials is not an ingest")
        XCTAssertFalse(shell.workspaceCommandsEnabled, "⌘K belongs to the hidden Workspace")
    }

    func testSwitcherEntriesFollowVisibleAreas() {
        XCTAssertEqual(
            AreaCommands.entries(visibleAreas: [.workspace, .agents, .credentials]).map(\.title),
            ["Show Workspace", "Show Agents", "Show Credentials"])
        XCTAssertEqual(
            AreaCommands.entries(visibleAreas: [.workspace, .credentials]).map(\.digit), ["1", "2"])
        XCTAssertEqual(AreaSwitcher.accessibilityIdentifier(for: .credentials), "symdesk-area-credentials")
        XCTAssertTrue(AreaCommands.workspaceCommandsEnabled(selected: nil))
        XCTAssertFalse(AreaCommands.workspaceCommandsEnabled(selected: .credentials))
    }

    /// The page moved with `git mv`; all of its files are compiled by the
    /// Desktop app target, and no Brain app source tree is left to own them.
    func testCredentialsPageHasADesktopHome() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let home = root.appending(path: "Sources/SymDeskApp/Credentials")
        for name in ["CredentialsPage.swift", "CredentialEntries.swift", "CredentialRequests.swift",
                     "CredentialEditor.swift", "CredentialValues.swift"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: home.appending(path: name).path), name)
        }
        // `git rm` removes the files but can leave empty directories behind;
        // what matters is that no app Swift source is left there to be built.
        for old in ["brain/Sources/SymBrainApp", "brain/Sources/SymBrainMobile"] {
            let dir = root.appending(path: old)
            let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL } ?? []
            XCTAssertFalse(files.contains { $0.pathExtension == "swift" }, old)
        }
        // General settings is always available: a user without symvault can
        // still show the area and read the install hint from the page.
        let settings = try String(
            contentsOf: root.appending(path: "Sources/SymDeskApp/UI/DeskSettingsView.swift"),
            encoding: .utf8)
        XCTAssertTrue(settings.contains("Show Credentials Area"))
    }
}
