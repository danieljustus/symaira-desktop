import AppKit
import Foundation
import SymBrainCore

/// The app's connection to the `symbrain` CLI: where the binary is found, the
/// reachability status and the detection probe. One instance serves the whole
/// app; the Agents area and Settings read it, Workspace code never does.
///
/// Lookup order is `BinaryLocator`'s: the user override
/// (`brain.binaryPathOverride`), `Contents/Resources` and the executable
/// directory of the app bundle, `PATH`, then `~/.symaira/bin` and the Homebrew
/// prefixes. With nothing embedded in the bundle the result is the one the
/// Brain app had.
@MainActor
final class BrainConnection: ObservableObject {
    static let shared = BrainConnection()

    /// Shown where `symbrain` is missing and the user can act on it.
    static let installHint =
        "Run `brew install danieljustus/tap/symbrain` to install it, or choose its location below."

    let status = AppStatus()
    let probe: AgentsProbe

    /// The client for the current override. A new value re-keys whatever was
    /// built from the old one.
    @Published private(set) var client: SymBrainClient
    /// Counts client rebuilds, so pages can re-key themselves.
    @Published private(set) var generation = 0

    private let defaults: UserDefaults
    private let clientFactory: (String) -> SymBrainClient
    private var activationObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard, probe: AgentsProbe? = nil,
        clientFactory: @escaping (String) -> SymBrainClient = BrainConnection.makeClient
    ) {
        self.defaults = defaults
        self.probe = probe ?? AgentsProbe(defaults: defaults)
        self.clientFactory = clientFactory
        client = clientFactory(defaults.string(forKey: AgentsPreferenceKey.binaryPathOverride) ?? "")
    }

    /// The standard client: user override first, then the app bundle, `PATH`
    /// and the Homebrew prefixes.
    nonisolated static func makeClient(overridePath: String) -> SymBrainClient {
        let trimmed = overridePath.trimmingCharacters(in: .whitespaces)
        return SymBrainClient(
            userOverride: trimmed.isEmpty ? nil : URL(fileURLWithPath: trimmed), bundle: Bundle.main)
    }

    var binaryPathOverride: String {
        defaults.string(forKey: AgentsPreferenceKey.binaryPathOverride) ?? ""
    }

    /// Stores the override (an empty path means auto-detect), rebuilds the
    /// client and re-checks the status. Applied on demand, not per keystroke.
    func apply(binaryPath: String) {
        let trimmed = binaryPath.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: AgentsPreferenceKey.binaryPathOverride)
        } else {
            defaults.set(trimmed, forKey: AgentsPreferenceKey.binaryPathOverride)
        }
        client = clientFactory(trimmed)
        generation += 1
    }

    // MARK: - Status and detection

    func refreshStatus() async {
        await status.refresh(client: client)
    }

    /// Runs the detection probe against the current client. Returns the
    /// probe's own task; it is independent of the caller.
    @discardableResult
    func refreshDetection() -> Task<Void, Never> {
        let client = client
        return probe.refresh { try await AgentsProbe.harnesses(in: client.doctor()) }
    }

    // MARK: - Launch

    /// A probe at launch only matters when it can change what is shown: the
    /// area has pages and the mode is automatic. Otherwise no process starts.
    static func shouldProbeAtLaunch(mode: AgentsAreaMode, pagesAvailable: Bool) -> Bool {
        pagesAvailable && mode == .automatic
    }

    /// Called once at app start, outside any view. Probes now if it matters,
    /// and again when the app becomes active with a result older than an hour.
    func start() {
        guard activationObserver == nil else { return }
        if Self.shouldProbeAtLaunch(mode: AgentsAreaMode.stored(in: defaults), pagesAvailable: AgentsAreaGate.pagesAvailable()) {
            refreshDetection()
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let mode = AgentsAreaMode.stored(in: self.defaults)
                if Self.shouldProbeAtLaunch(mode: mode, pagesAvailable: AgentsAreaGate.pagesAvailable()),
                    self.probe.isStale
                {
                    self.refreshDetection()
                }
            }
        }
    }
}
