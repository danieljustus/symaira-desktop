import Combine
import Foundation

/// What the rest of the app may know about the Agents area: whether it is
/// visible. The mode, the probe and the client stay behind this type
/// (`AgentBoundaryTests`). It republishes when the Agents mode or the
/// detection result changes, so the window body re-evaluates the switcher.
///
/// It observes only the Agents mode and the detection result (not the probe's
/// progress), so no write elsewhere in the app re-renders a window because of
/// Agents.
@MainActor
final class AgentsAreaState: ObservableObject {
    static let shared = AgentsAreaState()

    private let connection: BrainConnection
    private let defaults: UserDefaults
    private var subscriptions: Set<AnyCancellable> = []

    init(connection: BrainConnection = .shared, defaults: UserDefaults = .standard) {
        self.connection = connection
        self.defaults = defaults

        // Only the detection result matters here, not the probe's progress.
        connection.probe.$detected
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        modeChanges(in: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    /// `defaults` posts a notification for every key in the process, from any
    /// thread. This reads the mode on each post and passes on only a change of
    /// it. Not main-actor isolated: its closures run on the posting thread.
    private nonisolated func modeChanges(in defaults: UserDefaults) -> AnyPublisher<AgentsAreaMode, Never> {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .map { _ in AgentsAreaMode.stored(in: defaults) }
            .prepend(AgentsAreaMode.stored(in: defaults))
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
    }

    /// Whether the Agents area is shown. `inside` and `wasVisible` carry the
    /// per-window hysteresis (`AreaVisibility.agentsVisible`).
    func isVisible(inside: Bool = false, wasVisible: Bool = false) -> Bool {
        AreaVisibility.agentsVisible(
            mode: AgentsAreaMode.stored(in: defaults), detected: connection.probe.detected,
            inside: inside, wasVisible: wasVisible)
    }

    /// Whether Settings shows the Agents tab (see `AreaVisibility.agentsSettingsTabVisible`).
    var showsSettingsTab: Bool {
        AreaVisibility.agentsSettingsTabVisible(
            mode: AgentsAreaMode.stored(in: defaults), areaVisible: isVisible())
    }

    /// The window's area decisions from the live visibility (see `AreaShell`).
    func shell(
        storedArea: String?, wasVisible: Bool, vaultConfigured: Bool, coreReady: Bool
    ) -> AreaShell {
        AreaShell(
            agentsVisible: isVisible(
                inside: storedArea == DeskArea.agents.rawValue, wasVisible: wasVisible),
            storedArea: storedArea, vaultConfigured: vaultConfigured, coreReady: coreReady)
    }

    /// Called once at app start, outside any view.
    func start() {
        connection.start()
    }
}
