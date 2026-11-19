import Combine
import Foundation

/// What the rest of the app may know about the Agents area: whether it is
/// visible. The mode, the probe and the client stay behind this type
/// (`AgentBoundaryTests`). It republishes when the mode or the detection
/// changes, so the window body re-evaluates the switcher.
@MainActor
final class AgentsAreaState: ObservableObject {
    static let shared = AgentsAreaState()

    private let connection: BrainConnection
    private let defaults: UserDefaults
    private let pagesAvailableOverride: Bool?
    private var subscriptions: Set<AnyCancellable> = []

    init(
        connection: BrainConnection = .shared, defaults: UserDefaults = .standard,
        pagesAvailable: Bool? = nil
    ) {
        self.connection = connection
        self.defaults = defaults
        pagesAvailableOverride = pagesAvailable
        connection.probe.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        // `defaults` also posts for unrelated keys; a redundant refresh of the
        // window body costs nothing next to a stale sidebar.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    var pagesAvailable: Bool {
        pagesAvailableOverride ?? AgentsAreaGate.pagesAvailable(defaults: defaults)
    }

    /// Whether the Agents area is shown. `inside` and `wasVisible` carry the
    /// per-window hysteresis (`AreaVisibility.agentsVisible`).
    func isVisible(inside: Bool = false, wasVisible: Bool = false) -> Bool {
        AreaVisibility.agentsVisible(
            mode: AgentsAreaMode.stored(in: defaults), detected: connection.probe.detected,
            pagesAvailable: pagesAvailable, inside: inside, wasVisible: wasVisible)
    }

    /// Called once at app start, outside any view.
    func start() {
        connection.start()
    }
}
