import Foundation
import SymairaCLIRunner

/// The `version --json` document of `symdesk` and `symbrain`:
/// `{"tool":"symbrain","version":"0.13.3","schema_version":1}`.
struct ToolVersion: Decodable, Equatable, Sendable {
    let tool: String?
    let version: String
    let schemaVersion: Int

    init(tool: String?, version: String, schemaVersion: Int) {
        self.tool = tool
        self.version = version
        self.schemaVersion = schemaVersion
    }
}

/// What the About block knows about one tool. Each tool has its own
/// unavailable state; one missing tool never hides the other's answer.
enum ToolVersionState: Equatable {
    case checking
    case available(ToolVersion)
    /// Nothing was run, and why (the Agents area is off).
    case notChecked(String)
    /// The tool could not be found or did not answer; the reason is the next step.
    case unavailable(String)

    var displayVersion: String {
        switch self {
        case .checking: "Checking…"
        case .available(let info): info.version
        case .notChecked(let reason): reason
        case .unavailable(let reason): reason
        }
    }

    var displaySchema: String? {
        if case .available(let info) = self { return "\(info.schemaVersion)" }
        return nil
    }
}

/// Where a tool's binary is, or why it is not available.
enum ToolLocation: Equatable {
    case found(URL)
    case notChecked(String)
    case unavailable(String)
}

/// The About block: the app's own version plus `symdesk` and `symbrain` as
/// each reports itself. Both probes are bounded and killable
/// (`ProbeProcess`), and neither runs unless the block is on screen.
@MainActor
final class AboutModel: ObservableObject {
    @Published private(set) var symdesk: ToolVersionState = .checking
    @Published private(set) var symbrain: ToolVersionState = .checking

    /// How long `version --json` may take before the tool counts as not answering.
    static let defaultTimeout: Duration = .seconds(10)

    private let locateSymdesk: @MainActor () -> ToolLocation
    private let locateSymbrain: @MainActor () -> ToolLocation
    private let timeout: Duration

    init(
        locateSymdesk: @escaping @MainActor () -> ToolLocation,
        locateSymbrain: @escaping @MainActor () -> ToolLocation,
        timeout: Duration = AboutModel.defaultTimeout
    ) {
        self.locateSymdesk = locateSymdesk
        self.locateSymbrain = locateSymbrain
        self.timeout = timeout
    }

    /// The running app, as `0.13.3 (3)`.
    static func appVersion(bundle: Bundle = .main) -> String {
        let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String
        switch (short?.isEmpty ?? true, build?.isEmpty ?? true) {
        case (true, true): return "unknown"
        case (false, true): return short ?? "unknown"
        case (true, false): return "build \(build ?? "")"
        case (false, false): return "\(short ?? "") (\(build ?? ""))"
        }
    }

    func refresh() async {
        symdesk = .checking
        symbrain = .checking
        let timeout = timeout
        // Located here, on the main actor; only the bounded processes run off it.
        let deskLocation = locateSymdesk()
        let brainLocation = locateSymbrain()
        async let desk = Self.probe(deskLocation, tool: "symdesk", timeout: timeout)
        async let brain = Self.probe(brainLocation, tool: "symbrain", timeout: timeout)
        let (deskState, brainState) = await (desk, brain)
        guard !Task.isCancelled else { return }
        symdesk = deskState
        symbrain = brainState
    }

    nonisolated static func probe(_ location: ToolLocation, tool: String, timeout: Duration) async -> ToolVersionState {
        switch location {
        case .notChecked(let reason):
            return .notChecked(reason)
        case .unavailable(let reason):
            return .unavailable(reason)
        case .found(let binary):
            do {
                let info = try await ProbeProcess.bounded(timeout: timeout) {
                    try await ProbeProcess.runDecoding(
                        ToolVersion.self, executable: binary, arguments: ["version", "--json"])
                }
                return .available(info)
            } catch is CancellationError {
                return .checking
            } catch is ProbeProcess.TimedOut {
                return .unavailable("\(tool) did not answer in time")
            } catch {
                return .unavailable("\(tool) could not report its version: \(error.localizedDescription)")
            }
        }
    }
}

/// Where `symdesk` is, as the About block asks for it. `symbrain` is located by
/// the Agents side (`BrainAboutLocation`) and handed in as a closure.
enum AboutLocator {
    /// `symdesk` as the app already found it (`DeskCore`); nothing is searched
    /// again. With a server connection there is no local core.
    static func symdesk(core: URL?, isRemote: Bool) -> ToolLocation {
        if let core { return .found(core) }
        if isRemote { return .unavailable("Connected to a SymDesk Server; no local symdesk is used.") }
        return .unavailable("symdesk was not found, or the app has not finished starting it.")
    }
}
