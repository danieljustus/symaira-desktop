import AppKit
import Foundation
import SymBrainCore
import SymairaCLIRunner

/// Why the Brain connection cannot run a command at all.
enum BrainConnectionError: Error, Equatable {
    /// The path in Settings is not usable; nothing else is tried in its place.
    case invalidOverride(String)

    var message: String {
        switch self {
        case .invalidOverride(let reason): "The CLI path in Settings is not usable. \(reason)"
        }
    }
}

/// The app's connection to the `symbrain` CLI: where the binary is found, the
/// reachability status and the detection probe. One instance serves the whole
/// app; the Agents area and Settings read it, Workspace code never does.
///
/// Lookup order is `BinaryLocator`'s: the user override
/// (`brain.binaryPathOverride`), `Contents/Resources` and the executable
/// directory of the app bundle, `PATH`, then `~/.symaira/bin` and the Homebrew
/// prefixes. With nothing embedded in the bundle the result is the one the
/// Brain app had. An override that is not an absolute path to an executable
/// file is reported (`overrideState`) and stops the lookup: it is never
/// replaced by another binary.
@MainActor
final class BrainConnection: ObservableObject {
    static let shared = BrainConnection()

    /// Shown where `symbrain` is missing and the user can act on it.
    static let installHint =
        "Run `brew install danieljustus/tap/symaira` to install it, or choose its location below."

    let status = AppStatus()
    let probe: AgentsProbe

    /// The client for the current override. A new value re-keys whatever was
    /// built from the old one.
    @Published private(set) var client: SymBrainClient
    /// Counts client rebuilds, so pages can re-key themselves.
    @Published private(set) var generation = 0
    /// What the stored override amounts to (checked when it is applied and
    /// again before every use).
    @Published private(set) var overrideState: BrainBinaryOverride
    /// The absolute path of the `symbrain` that a command would run, as of the
    /// last status check; nil when none is found or the override is invalid.
    @Published private(set) var resolvedBinaryPath: String?

    private let defaults: UserDefaults
    private let home: String
    private let clientFactory: (String) -> SymBrainClient
    private var activationObserver: NSObjectProtocol?
    private var statusGeneration = -1
    /// The status check in flight, with the client generation it was started for.
    private var statusRun: (generation: Int, task: Task<Void, Never>)?

    init(
        defaults: UserDefaults = .standard, probe: AgentsProbe? = nil, home: String = NSHomeDirectory(),
        clientFactory: ((String) -> SymBrainClient)? = nil
    ) {
        self.defaults = defaults
        self.home = home
        self.probe = probe ?? AgentsProbe(defaults: defaults)
        let factory = clientFactory ?? { BrainConnection.makeClient(overridePath: $0, home: home) }
        self.clientFactory = factory
        let stored = defaults.string(forKey: AgentsPreferenceKey.binaryPathOverride) ?? ""
        client = factory(stored)
        overrideState = BrainBinaryOverride.validate(stored, home: home)
    }

    /// Where an automatic lookup also searches, after the app bundle and PATH.
    nonisolated static func installDirectories(home: String) -> [String] {
        [home + "/.symaira/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    /// The standard client: a valid user override first, then the app bundle,
    /// `PATH` and the install folders. An invalid override gets a client that
    /// finds nothing, so it cannot be answered by some other binary.
    nonisolated static func makeClient(overridePath: String, home: String = NSHomeDirectory()) -> SymBrainClient {
        switch BrainBinaryOverride.validate(overridePath, home: home) {
        case .automatic:
            return SymBrainClient(
                extraDirectories: installDirectories(home: home), bundle: Bundle.main, home: home)
        case .valid(let url):
            return SymBrainClient(
                userOverride: url, extraDirectories: installDirectories(home: home), bundle: Bundle.main,
                home: home)
        case .invalid:
            return SymBrainClient(searchPATH: "", extraDirectories: [], bundle: nil, home: home)
        }
    }

    var binaryPathOverride: String {
        defaults.string(forKey: AgentsPreferenceKey.binaryPathOverride) ?? ""
    }

    /// Stores the override (an empty path means auto-detect), rebuilds the
    /// client and re-checks the status. Applied on demand, not per keystroke.
    /// A probe that is still running for the old path is stopped and the
    /// failure backoff starts over.
    func apply(binaryPath: String) {
        let trimmed = binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: AgentsPreferenceKey.binaryPathOverride)
        } else {
            defaults.set(trimmed, forKey: AgentsPreferenceKey.binaryPathOverride)
        }
        client = clientFactory(trimmed)
        overrideState = BrainBinaryOverride.validate(trimmed, home: home)
        resolvedBinaryPath = nil
        generation += 1
        probe.cancel()
        probe.resetBackoff()
        if Self.shouldProbeAtLaunch(mode: AgentsAreaMode.stored(in: defaults)) {
            refreshDetection()
        }
    }

    // MARK: - Status and detection

    /// Checks the stored override again (the file may be gone since), shows
    /// the binary that would run, and asks it for its version. The status
    /// line shows "checking" on the first check and after a changed path only.
    ///
    /// Callers that ask while a check for the same path is running (the
    /// sidebar and the Overview page both do when the page opens) share that
    /// run: one `symbrain version`, not one that kills the other. A later call
    /// is a new run; nothing is cached.
    func refreshStatus() async {
        if let run = statusRun, run.generation == generation {
            await run.task.value
            return
        }
        let mine = generation
        let task = Task { @MainActor [self] in await runStatusCheck() }
        statusRun = (mine, task)
        await task.value
        if let run = statusRun, run.task == task { statusRun = nil }
    }

    private func runStatusCheck() async {
        let state = BrainBinaryOverride.validate(binaryPathOverride, home: home)
        overrideState = state
        let showsChecking = statusGeneration != generation
        statusGeneration = generation
        if let reason = state.reason {
            resolvedBinaryPath = nil
            status.markInvalidOverride(reason)
            return
        }
        resolvedBinaryPath = client.resolveBinary()?.path
        await status.refresh(client: client, showsChecking: showsChecking)
    }

    /// Runs the detection probe against the current client. Returns the
    /// probe's own task; it is independent of the caller. While a probe is
    /// running a second one is not started: the running task is returned.
    @discardableResult
    func refreshDetection() -> Task<Void, Never> {
        if let running = probe.runningTask { return running }
        let client = client
        let state = BrainBinaryOverride.validate(binaryPathOverride, home: home)
        return probe.refresh {
            if let reason = state.reason { throw BrainConnectionError.invalidOverride(reason) }
            guard let binary = client.resolveBinary() else {
                throw CLIRunnerError.binaryNotFound(tool: client.resolvedToolName)
            }
            let command = client.preferredArguments(["doctor", "--json"])
            return AgentsProbe.harnesses(
                in: try await Self.doctorReport(binary: binary, arguments: command))
        }
    }

    /// `symaira agents doctor --json` (or `symbrain doctor --json`) with the
    /// process killed if the probe is cancelled or times out.
    nonisolated static func doctorReport(
        binary: URL, arguments: [String] = ["doctor", "--json"]
    ) async throws -> BrainDoctorReport {
        try await ProbeProcess.runDecoding(
            BrainDoctorReport.self, executable: binary, arguments: arguments)
    }

    // MARK: - Launch

    /// A probe at launch only matters when it can change what is shown: the
    /// mode is automatic. With `on` or `off` no process starts. Without a
    /// `symbrain` binary the probe is a file lookup and ends at once.
    static func shouldProbeAtLaunch(mode: AgentsAreaMode) -> Bool {
        mode == .automatic
    }

    /// Called once at app start, outside any view. Probes now if it matters,
    /// and again when the app becomes active with a result older than an hour.
    func start() {
        guard activationObserver == nil else { return }
        if Self.shouldProbeAtLaunch(mode: AgentsAreaMode.stored(in: defaults)) {
            refreshDetection()
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let mode = AgentsAreaMode.stored(in: self.defaults)
                if Self.shouldProbeAtLaunch(mode: mode), self.probe.isDueForAutomaticRefresh()
                {
                    self.refreshDetection()
                }
            }
        }
    }
}
