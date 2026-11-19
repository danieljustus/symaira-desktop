import Combine
import XCTest

@testable import SymDesk

/// What makes the window body re-evaluate (module plan A2.2, review I4): only
/// a change of the Agents mode or of the detection, never an unrelated
/// defaults write, and no subscription at all while the area cannot be shown.
@MainActor
final class AgentsAreaStateTests: XCTestCase {
    private var suites: [String] = []
    private var cancellables: Set<AnyCancellable> = []

    override func tearDown() async throws {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suites = []
        cancellables = []
        try await super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "agents-area-state-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeState(defaults: UserDefaults) -> (AgentsAreaState, BrainConnection) {
        let connection = BrainConnection(
            defaults: defaults, probe: AgentsProbe(defaults: defaults),
            clientFactory: { _ in BrainConnection.makeClient(overridePath: "") })
        return (AgentsAreaState(connection: connection, defaults: defaults), connection)
    }

    /// Spins the main run loop so notifications and main-queue hops are delivered.
    private func settle(_ seconds: Double = 0.3) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func countPublishes(of state: AgentsAreaState) -> Counter {
        let counter = Counter()
        state.objectWillChange.sink { counter.value += 1 }.store(in: &cancellables)
        return counter
    }

    final class Counter { var value = 0 }

    func testAnUnrelatedDefaultsWriteDoesNotRepublish() async {
        let defaults = makeDefaults()
        let (state, _) = makeState(defaults: defaults)
        let counter = countPublishes(of: state)
        defaults.set("x", forKey: "some.other.key")
        defaults.set(true, forKey: "isBlockMode")
        await settle()
        XCTAssertEqual(counter.value, 0)
    }

    func testAModeChangeRepublishesOnce() async {
        let defaults = makeDefaults()
        let (state, _) = makeState(defaults: defaults)
        let counter = countPublishes(of: state)
        defaults.set("on", forKey: AgentsPreferenceKey.areaMode)
        await settle()
        XCTAssertEqual(counter.value, 1)
        // Writing the same value again, or another key, changes nothing.
        defaults.set("on", forKey: AgentsPreferenceKey.areaMode)
        defaults.set("y", forKey: "unrelated")
        await settle()
        XCTAssertEqual(counter.value, 1)
        XCTAssertTrue(state.isVisible())
    }

    /// The Settings tab also depends on the probe's outcome and the stored
    /// path, so those republish too, once per change.
    func testAProbeOutcomeAndAPathChangeRepublish() async {
        let defaults = makeDefaults()
        let (state, connection) = makeState(defaults: defaults)
        let counter = countPublishes(of: state)
        await connection.probe.refresh { [] }.value
        XCTAssertEqual(counter.value, 1, "binary missing -> no harness: the outcome changed")
        await connection.probe.refresh { [] }.value
        XCTAssertEqual(counter.value, 1, "the same outcome again changes nothing")
        defaults.set("/usr/bin/false", forKey: AgentsPreferenceKey.binaryPathOverride)
        await settle()
        XCTAssertEqual(counter.value, 2)
        defaults.set("/usr/bin/false", forKey: AgentsPreferenceKey.binaryPathOverride)
        await settle()
        XCTAssertEqual(counter.value, 2)
        withExtendedLifetime(state) {}
    }
}
