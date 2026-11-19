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

    private final class Calls { var branches: [String] = [] }

    private func mounted(vaultConfigured: Bool, agents: AgentsAreaState) -> [String] {
        let calls = Calls()
        let view = MainWindowMount(
            vaultConfigured: vaultConfigured, agents: agents,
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
}
