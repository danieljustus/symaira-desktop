import AppKit
import Combine
import SwiftUI
import XCTest

@testable import SymDesk

/// The window the app scene mounts (`MainWindowMount`): the shell when there
/// is a vault, or when Agents is visible and can work without one (decision
/// D3); otherwise the full-window onboarding. Hosted in a real `NSHostingView`
/// with a live `AgentsAreaState` over an isolated defaults suite; the
/// closures record which branch ran.
@MainActor
final class MainWindowMountTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suites = []
        super.tearDown()
    }

    private func makeState(mode: String?, detected: Bool) async -> AgentsAreaState {
        let name = "main-window-mount-\(UUID().uuidString)"
        suites.append(name)
        let defaults = UserDefaults(suiteName: name)!
        if let mode { defaults.set(mode, forKey: AgentsPreferenceKey.areaMode) }
        let probe = AgentsProbe(defaults: defaults)
        await probe.refresh { detected ? [AgentsProbe.Harness(name: "Claude Code", configFound: true)] : [] }.value
        let connection = BrainConnection(
            defaults: defaults, probe: probe, clientFactory: { _ in BrainConnection.makeClient(overridePath: "") })
        return AgentsAreaState(connection: connection, defaults: defaults)
    }

    private func makeCredentialsState(installed: Bool, mode: String? = nil) -> CredentialsAreaState {
        let name = "main-window-mount-credentials-\(UUID().uuidString)"
        suites.append(name)
        let defaults = UserDefaults(suiteName: name)!
        if let mode { defaults.set(mode, forKey: CredentialsPreferenceKey.areaMode) }
        return CredentialsAreaState(defaults: defaults, isVaultInstalled: { installed })
    }

    private final class Calls { var branches: [String] = [] }

    private func mounted(
        vaultConfigured: Bool, agents: AgentsAreaState, credentials: CredentialsAreaState? = nil
    ) -> [String] {
        let calls = Calls()
        let credentials = credentials ?? makeCredentialsState(installed: false)
        let view = MainWindowMount(
            vaultConfigured: vaultConfigured, agents: agents, credentials: credentials,
            shell: { calls.branches.append("shell"); return Text("shell") },
            fallback: { calls.branches.append("fallback"); return Text("fallback") })
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return Array(Set(calls.branches)).sorted()
    }

    func testAVaultAlwaysMountsTheShell() async {
        let agents = await makeState(mode: nil, detected: false)
        XCTAssertEqual(mounted(vaultConfigured: true, agents: agents), ["shell"])
    }

    func testWithoutAVaultAndWithoutAgentsTheOnboardingIsTheWindow() async {
        let agents = await makeState(mode: nil, detected: false)
        XCTAssertEqual(mounted(vaultConfigured: false, agents: agents), ["fallback"])
        let off = await makeState(mode: "off", detected: true)
        XCTAssertEqual(mounted(vaultConfigured: false, agents: off), ["fallback"], "hidden by the user")
    }

    func testWithoutAVaultAVisibleAgentsAreaKeepsTheShellUp() async {
        let detected = await makeState(mode: nil, detected: true)
        XCTAssertEqual(mounted(vaultConfigured: false, agents: detected), ["shell"])
        let on = await makeState(mode: "on", detected: false)
        XCTAssertEqual(mounted(vaultConfigured: false, agents: on), ["shell"])
    }

    /// A5a-2: Credentials is the second area that can be used without a
    /// document vault. A service found by the file check mounts the shell;
    /// `off` hides the area and restores the onboarding.
    func testWithoutAVaultAVisibleCredentialsAreaKeepsTheShellUp() async {
        let agents = await makeState(mode: "off", detected: false)
        XCTAssertEqual(
            mounted(vaultConfigured: false, agents: agents,
                    credentials: makeCredentialsState(installed: true)),
            ["shell"])
        XCTAssertEqual(
            mounted(vaultConfigured: false, agents: agents,
                    credentials: makeCredentialsState(installed: false, mode: "on")),
            ["shell"])
        XCTAssertEqual(
            mounted(vaultConfigured: false, agents: agents,
                    credentials: makeCredentialsState(installed: true, mode: "off")),
            ["fallback"])
    }
}
