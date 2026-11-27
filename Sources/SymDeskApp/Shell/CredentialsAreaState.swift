import Combine
import Foundation
import SymBrainCore

/// Visibility modes of the Credentials area (`navigation.md` section 3). The
/// default follows the presence of the credential service; `on` and `off` are
/// explicit user choices in presentation state only.
enum CredentialsAreaMode: String, CaseIterable, Identifiable {
    case automatic
    case on
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .on: "Always Show"
        case .off: "Hide"
        }
    }

    static func stored(in defaults: UserDefaults = .standard) -> CredentialsAreaMode {
        defaults.string(forKey: CredentialsPreferenceKey.areaMode)
            .flatMap(CredentialsAreaMode.init(rawValue:)) ?? .automatic
    }
}

/// Preference keys of the Credentials area. No secret is ever stored here.
enum CredentialsPreferenceKey {
    static let areaMode = "credentials.areaMode"
}

/// The app-level state of the Credentials area.
///
/// Detection is a file check through the pinned `symvault` binary resolution —
/// no process is started and no vault is unlocked. It is computed once at app
/// start (and on demand by `refresh`) so a window rebuild cannot turn detection
/// into a flicker. Only visibility-related settings publish changes.
@MainActor
final class CredentialsAreaState: ObservableObject {
    static let shared = CredentialsAreaState()

    private let defaults: UserDefaults
    private let isVaultInstalled: () -> Bool
    private var subscriptions: Set<AnyCancellable> = []

    @Published private(set) var detected: Bool

    init(defaults: UserDefaults = .standard, isVaultInstalled: @escaping () -> Bool = {
        VaultClient().isInstalled
    }) {
        self.defaults = defaults
        self.isVaultInstalled = isVaultInstalled
        detected = isVaultInstalled()

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .compactMap { _ in defaults.string(forKey: CredentialsPreferenceKey.areaMode) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    /// Re-check the pinned binary at app start. Nothing is launched.
    func refresh() {
        let next = isVaultInstalled()
        if next != detected {
            detected = next
            objectWillChange.send()
        }
    }

    /// Whether the area is shown. `inside` and `wasVisible` carry the
    /// per-window hysteresis of `AreaVisibility.credentialsVisible`.
    func isVisible(inside: Bool = false, wasVisible: Bool = false) -> Bool {
        AreaVisibility.credentialsVisible(
            mode: CredentialsAreaMode.stored(in: defaults), detected: detected,
            inside: inside, wasVisible: wasVisible)
    }
}
