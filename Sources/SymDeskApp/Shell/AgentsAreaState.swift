import Combine
import Foundation

/// What the rest of the app may know about the Agents area: whether it is
/// visible. The mode, the probe and the client stay behind this type
/// (`AgentBoundaryTests`). It republishes when the Agents mode or the
/// detection result changes, so the window body re-evaluates the switcher.
///
/// While the area has no pages (`pagesAvailable` is false, as in every
/// release build) nothing is observed at all: no defaults notification, no
/// probe subscription, so no write elsewhere in the app can re-render a
/// window because of Agents.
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
        guard self.pagesAvailable else { return }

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
