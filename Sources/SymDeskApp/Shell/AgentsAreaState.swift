import Combine
import Foundation

/// What the rest of the app may know about the Agents area: whether it is
/// visible. The mode, the probe and the client stay behind this type
/// (`AgentBoundaryTests`). It republishes when the Agents mode, the binary
/// path or the detection result changes, so the window body re-evaluates the
/// switcher.
///
/// It observes only those (not the probe's progress), so no write elsewhere in
/// the app re-renders a window because of Agents.
@MainActor
final class AgentsAreaState: ObservableObject {
    static let shared = AgentsAreaState()

    private let connection: BrainConnection
    private let defaults: UserDefaults
    private var subscriptions: Set<AnyCancellable> = []
    /// A harness was detected in this session (or by the cached answer the app
    /// started with): the Settings tab stays once the area has been shown.
    private var harnessSeenInSession: Bool

    init(connection: BrainConnection = .shared, defaults: UserDefaults = .standard) {
        self.connection = connection
        self.defaults = defaults
        harnessSeenInSession = connection.probe.detected

        // Only the detection result matters here, not the probe's progress.
        connection.probe.$detected
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] detected in
                if detected { self?.harnessSeenInSession = true }
                self?.objectWillChange.send()
            }
            .store(in: &subscriptions)

        // "symbrain found" (any answer but "no binary") decides the Settings tab.
        connection.probe.$outcome
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        settingChanges(in: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    /// The two stored settings the visible decisions read.
    private struct WatchedSettings: Equatable {
        let mode: AgentsAreaMode
        let binaryPathOverride: String

        init(_ defaults: UserDefaults) {
            mode = AgentsAreaMode.stored(in: defaults)
            binaryPathOverride = defaults.string(forKey: AgentsPreferenceKey.binaryPathOverride) ?? ""
        }
    }

    /// `defaults` posts a notification for every key in the process, from any
    /// thread. This reads the settings on each post and passes on only a change
    /// of them. Not main-actor isolated: its closures run on the posting thread.
    private nonisolated func settingChanges(in defaults: UserDefaults) -> AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .map { _ in WatchedSettings(defaults) }
            .prepend(WatchedSettings(defaults))
            .removeDuplicates()
            .dropFirst()
            .map { _ in () }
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
            mode: AgentsAreaMode.stored(in: defaults), areaVisible: isVisible(), evidence: settingsTabEvidence)
    }

    private var settingsTabEvidence: AreaVisibility.SettingsTabEvidence {
        let outcome = connection.probe.outcome
        return AreaVisibility.SettingsTabEvidence(
            symbrainFound: outcome != nil && outcome != .binaryMissing,
            overrideSet: !connection.binaryPathOverride.isEmpty,
            harnessSeenInSession: harnessSeenInSession)
    }

    /// The window's area decisions from the live visibility (see `AreaShell`).
    func shell(
        storedArea: String?, wasVisible: Bool, credentialsVisible: Bool = false,
        vaultConfigured: Bool, coreReady: Bool
    ) -> AreaShell {
        AreaShell(
            agentsVisible: isVisible(
                inside: storedArea == DeskArea.agents.rawValue, wasVisible: wasVisible),
            credentialsVisible: credentialsVisible,
            storedArea: storedArea, vaultConfigured: vaultConfigured, coreReady: coreReady)
    }

    /// Called once at app start, outside any view.
    func start() {
        connection.start()
    }
}
