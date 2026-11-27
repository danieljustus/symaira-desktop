import SwiftUI
import SymBrainCore
import SymairaCLIRunner
import SymairaTheme

/// Reachability of the `symbrain` CLI, shown persistently in the Agents
/// sidebar and in Settings (STATE-4) so an unreachable backend is never only
/// a silent empty page. The Brain app (which keeps building until A5)
/// compiles this same file in place; there is one `AppStatus`.
@MainActor
final class AppStatus: ObservableObject {
    enum State: Equatable {
        case checking
        case ready(version: String)
        case missing
        case failed(String)
        /// The path the user entered cannot be used (reason as next step).
        case invalidOverride(String)
    }

    @Published private(set) var state: State = .checking
    /// The last `symbrain version --json` answer while the state is `.ready`
    /// (its schema version is shown in Settings ▸ Agents); nil otherwise.
    @Published private(set) var versionInfo: VersionInfo?
    private var probe: Task<VersionInfo, Error>?

    /// How long `symbrain version --json` may take before the status reads
    /// "not responding".
    static let defaultTimeout: Duration = .seconds(10)
    private let timeout: Duration

    init(timeout: Duration = AppStatus.defaultTimeout) {
        self.timeout = timeout
    }

    /// `symaira agents version --json` (or `symbrain version --json`) through
    /// `ProbeProcess`, with a hard bound: a binary that hangs or ignores
    /// SIGTERM is killed (process group, SIGKILL after the grace period) and
    /// reported, never waited for.
    nonisolated static func version(client: SymBrainClient, timeout: Duration) async throws -> VersionInfo {
        guard let binary = client.resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: client.resolvedToolName)
        }
        return try await ProbeProcess.bounded(timeout: timeout) {
            try await ProbeProcess.runDecoding(
                VersionInfo.self,
                executable: binary,
                arguments: client.preferredArguments(["version", "--json"]))
        }
    }

    /// The probe runs in its own task: SwiftUI cancels a view's `.task` when
    /// the window rebuilds during launch, and a cancelled probe must not read
    /// as "CLI not responding". A newer refresh supersedes an older one.
    ///
    /// The last state stays visible while a background refresh runs, so the
    /// status line does not flicker; `showsChecking` (first load, a changed
    /// path) puts `.checking` there until the answer arrives.
    func refresh(client: SymBrainClient, showsChecking: Bool = false) async {
        probe?.cancel()
        let timeout = timeout
        let task = Task { try await Self.version(client: client, timeout: timeout) }
        probe = task
        if showsChecking {
            state = .checking
            versionInfo = nil
        }
        do {
            let info = try await task.value
            guard probe == task else { return }
            state = .ready(version: info.version)
            versionInfo = info
        } catch is CancellationError {
            return
        } catch {
            guard probe == task else { return }
            versionInfo = nil
            if let cliError = error as? CLIRunnerError, case .binaryNotFound = cliError {
                state = .missing
            } else if error is ProbeProcess.TimedOut {
                state = .failed("Symaira did not respond in time")
            } else {
                state = .failed(formatError(error).message)
            }
        }
    }

    /// The configured path cannot be used: nothing is run, and whatever is
    /// still in flight for the previous path is dropped.
    func markInvalidOverride(_ reason: String) {
        probe?.cancel()
        probe = nil
        versionInfo = nil
        state = .invalidOverride(reason)
    }

    var label: String {
        switch state {
        case .checking: "Checking CLI…"
        case .ready(let version): "CLI \(version) connected"
        case .missing: "CLI not found"
        case .failed: "CLI not responding"
        case .invalidOverride: "CLI path not usable"
        }
    }

    /// The cause and the next step, for the states that have one (STATE-3).
    var guidance: String? {
        switch state {
        case .failed(let cause):
            "\(cause.hasSuffix(".") ? cause : cause + ".") Check that Symaira runs in a terminal "
                + "(symaira agents version), or choose another file below."
        case .invalidOverride(let reason):
            reason
        default:
            nil
        }
    }

    var tone: SymairaTone {
        switch state {
        case .checking: .neutral
        case .ready: .positive
        case .missing, .failed, .invalidOverride: .critical
        }
    }
}
