// ViewModels — @MainActor ObservableObject view models for the SymBrain screens.

#if os(macOS)
import Foundation
import AppKit
import SymairaCLIRunner
import SymairaToolKit

// MARK: - DashboardViewModel

@MainActor
public final class DashboardViewModel: ObservableObject {
    @Published public var versionInfo: VersionInfo?
    @Published public var doctorReport: BrainDoctorReport?
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    @Published public var isBinaryNotFound = false

    private let client: SymBrainClient

    public init(client: SymBrainClient) {
        self.client = client
    }

    public func refresh() async {
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        isBinaryNotFound = false
        defer { isLoading = false }

        do {
            async let v = client.version()
            async let d = client.doctor()
            versionInfo = try await v
            doctorReport = try await d
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
            if let cliError = error as? CLIRunnerError,
               case .binaryNotFound = cliError {
                isBinaryNotFound = true
            }
        }
    }
}

// MARK: - ProfilesViewModel

@MainActor
public final class ProfilesViewModel: ObservableObject {
    @Published public var profiles: [ProfileSummary] = []
    @Published public var selectedProfile: ProfileDetail?
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?

    private let client: SymBrainClient

    public init(client: SymBrainClient) {
        self.client = client
    }

    public func loadProfiles() async {
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        defer { isLoading = false }

        do {
            profiles = try await client.profileList()
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
        }
    }

    public func selectProfile(_ name: String) async {
        // Toggle: clicking the already-expanded profile collapses it.
        if selectedProfile?.name == name {
            selectedProfile = nil
            return
        }
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        defer { isLoading = false }

        do {
            selectedProfile = try await client.profileShow(name: name)
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
        }
    }

    public func addProfile(name: String, from template: String?) async -> Bool {
        do {
            _ = try await client.profileAdd(name: name, from: template)
            await loadProfiles()
            return true
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
            return false
        }
    }

    public func removeProfile(name: String) async -> Bool {
        do {
            _ = try await client.profileRemove(name: name)
            selectedProfile = nil
            await loadProfiles()
            return true
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
            return false
        }
    }
}

// MARK: - HarnessesViewModel

@MainActor
public final class HarnessesViewModel: ObservableObject {
    @Published public var harnesses: [HarnessStatus] = []
    @Published public var profiles: [ProfileSummary] = []
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    @Published public var operationResult: String?

    private let client: SymBrainClient

    public init(client: SymBrainClient) {
        self.client = client
    }

    public func refresh() async {
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        defer { isLoading = false }

        do {
            async let d = client.doctor()
            async let p = client.profileList()
            let report = try await d
            harnesses = report.harnesses
            profiles = try await p
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
        }
    }

    public func install(harness: String, profile: String, dryRun: Bool) async {
        do {
            operationResult = try await client.install(harness: harness, profile: profile, dryRun: dryRun)
            await refresh()
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
        }
    }

    public func uninstall(harness: String, dryRun: Bool) async {
        do {
            operationResult = try await client.uninstall(harness: harness, dryRun: dryRun)
            await refresh()
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
        }
    }
}

// MARK: - AuditViewModel

@MainActor
public final class AuditViewModel: ObservableObject {
    @Published public var entries: [AuditEntry] = []
    @Published public var profiles: [ProfileSummary] = []
    @Published public var selectedProfile: String?
    /// Restricts the log to one state-core server (`memory`, `vault`, …).
    @Published public var selectedServer: String?
    @Published public var isLoading = false

    private let client: SymBrainClient
    private let auditReader = AuditLogReader()

    public init(client: SymBrainClient) {
        self.client = client
    }

    public func refresh() async {
        isLoading = true
        defer { isLoading = false }

        entries = await auditReader.read(profile: selectedProfile, server: selectedServer, limit: 500)
    }

    public func loadProfiles() async {
        do {
            profiles = try await client.profileList()
        } catch {
            // Non-fatal: audit can work without profile list
        }
    }
}

// MARK: - SettingsViewModel

/// The `symbrain version --json` answer for the old Brain app's Settings.
/// Updates are not here: the Desktop app updates through `DeskUpdateModel`
/// (module plan section 5) and the old Brain app keeps its own update model
/// in its app target (`BrainUpdateViewModel`) until it is removed (A5).
@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published public var versionInfo: VersionInfo?
    @Published public var isLoading = false
    @Published public var errorMessage: String?

    private let client: SymBrainClient

    public init(client: SymBrainClient) {
        self.client = client
    }

    public func refresh() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            versionInfo = try await client.version()
        } catch {
            let friendly = formatError(error)
            errorMessage = friendly.message
        }
    }
}

// MARK: - SyncViewModel

/// Where a sync would write, judged against the file system at the moment of
/// asking: a remembered folder can be deleted or unmounted at any time.
public enum SyncProjectStatus: Equatable, Sendable {
    /// No folder was ever chosen. There is no default: the home folder and the
    /// app's working directory are never assumed.
    case notChosen
    /// A folder was chosen but is no longer an existing directory.
    case missing(String)
    case ready(String)
}

@MainActor
public final class SyncViewModel: ObservableObject {
    @Published public var syncSummary: SyncSummary?
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    /// Dry run is the safe state and the default; the page persists the
    /// user's choice under `brain.syncDryRun`.
    @Published public var dryRun = true
    @Published public var isBinaryNotFound = false
    /// The folder the user chose for `symbrain sync --project`. `nil` until
    /// they choose one; there is no default.
    @Published public private(set) var projectDirectory: String?
    /// The mode that produced `syncSummary`. The page labels a result with
    /// this, not with the current switch, so a preview is never shown as
    /// "Last Sync" after the switch moved on.
    @Published public private(set) var summaryWasDryRun = true
    /// The folder that produced `syncSummary`.
    @Published public private(set) var summaryProjectDirectory: String?
    /// The mode of the run in flight (meaningful while `isLoading`).
    @Published public private(set) var runIsDryRun = true
    /// True while a live (writing) sync runs. It is never cancelled and never
    /// overlapped: nothing else starts, and the folder cannot change.
    @Published public private(set) var isLiveRunning = false
    /// The folder a live sync was confirmed for. A confirmation covers one
    /// run in that folder only; it is used up by the run, voided by a mode
    /// change, and useless after the folder changed.
    @Published public private(set) var armedProject: String?

    private let client: SymBrainClient
    /// Bumped for every started, cancelled or reset operation. A completion
    /// whose token is no longer current is stale and touches nothing.
    private var generation = 0
    private var inFlight: Task<SyncSummary, Error>?

    /// - Parameter projectDirectory: the folder the sync resolves its targets
    ///   in. `nil` means none chosen: no sync can start.
    public init(client: SymBrainClient, projectDirectory: String? = nil) {
        self.client = client
        self.projectDirectory = Self.normalized(projectDirectory)
    }

    /// True when a live sync was confirmed for the current folder.
    public var liveSyncArmed: Bool {
        armedProject != nil && armedProject == projectDirectory
    }

    /// True when pressing Sync may run without a confirmation alert: only a
    /// dry-run preview, which writes nothing.
    public var canSyncImmediately: Bool {
        dryRun
    }

    public var projectStatus: SyncProjectStatus {
        Self.status(of: projectDirectory)
    }

    /// True when a sync can start (a usable folder; nothing live is running).
    public var canSync: Bool {
        if case .ready = projectStatus { return !isLiveRunning }
        return false
    }

    /// Existing directory, absolute path; checked at every call.
    public nonisolated static func status(of path: String?) -> SyncProjectStatus {
        guard let path = normalized(path) else { return .notChosen }
        var isDirectory: ObjCBool = false
        let exists = path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? .ready(path) : .missing(path)
    }

    private nonisolated static func normalized(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Chooses (or clears) the folder. Refused while a live sync runs, because
    /// that sync is writing into the old one. A change cancels a running
    /// preview, clears its result and voids a pending confirmation.
    @discardableResult
    public func selectProject(_ path: String?) -> Bool {
        if isLiveRunning { return false }
        let new = Self.normalized(path)
        guard new != projectDirectory else { return true }
        projectDirectory = new
        armedProject = nil
        cancelPreview()
        return true
    }

    /// Handles a Dry Run toggle change (#148). Entering dry-run mode
    /// refreshes the preview (safe — nothing is written). Leaving dry-run
    /// mode must NOT run a sync: it only clears the stale preview so
    /// results are shown as no longer current. Live syncs happen solely
    /// via Sync, after the confirmation. Either way a pending confirmation
    /// is void. A running live sync is not touched by either.
    public func dryRunChanged(to newValue: Bool) async {
        armedProject = nil
        if newValue {
            await sync()
        } else if !isLiveRunning {
            cancelPreview()
        }
    }

    /// Records that the user confirmed the next live sync in the current
    /// folder. Ignored without a usable folder.
    public func confirmLiveSync() {
        if case .ready(let project) = projectStatus { armedProject = project }
    }

    /// Clears the stale preview without touching the filesystem (#148).
    public func clearPreview() {
        syncSummary = nil
        errorMessage = nil
        errorDetail = nil
        isBinaryNotFound = false
    }

    /// Cancels a running preview (its completion becomes stale) and clears
    /// the shown result. Never reached while a live sync runs.
    private func cancelPreview() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        isLoading = false
        clearPreview()
    }

    /// Resolves a reported target path for display. The CLI reports paths
    /// under the project directory it was given; a relative one is resolved
    /// against the folder that run used so the UI shows the real absolute
    /// target.
    public func displayPath(for target: SyncTargetStatus) -> String {
        if target.path.hasPrefix("/") {
            return target.path
        }
        guard let base = summaryProjectDirectory ?? projectDirectory else { return target.path }
        return URL(fileURLWithPath: base)
            .appendingPathComponent(target.path)
            .standardizedFileURL
            .path
    }

    /// Runs the sync in the current mode, in the chosen folder.
    ///
    /// - A live run (dry run off) is refused unless `confirmLiveSync()` was
    ///   called for this folder since the last run.
    /// - Nothing starts without an existing chosen folder (checked now).
    /// - Syncs are serialized: a live run is never overlapped or cancelled
    ///   (a request during it is refused); a newer preview or live request
    ///   cancels a running preview, and the older one's completion is
    ///   ignored.
    public func sync() async {
        let dry = dryRun
        if isLiveRunning {
            armedProject = nil
            return
        }
        if !dry {
            guard liveSyncArmed else { return }
            armedProject = nil
        }
        guard case .ready(let project) = projectStatus else { return }

        generation += 1
        let token = generation
        inFlight?.cancel()
        runIsDryRun = dry
        isLiveRunning = !dry
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        isBinaryNotFound = false

        let client = self.client
        let task = Task { try await client.sync(dryRun: dry, projectDirectory: project) }
        inFlight = task
        let outcome = await task.result
        // A newer request or a reset took over: this result is stale.
        guard token == generation else { return }
        inFlight = nil
        isLoading = false
        isLiveRunning = false

        switch outcome {
        case .success(let summary):
            syncSummary = summary
            summaryWasDryRun = dry
            summaryProjectDirectory = project
        case .failure(let error):
            let friendly = formatError(error)
            errorMessage = friendly.message
            errorDetail = friendly.detail
            if let cliError = error as? CLIRunnerError,
               case .binaryNotFound = cliError {
                isBinaryNotFound = true
            }
        }
    }
}
#endif
