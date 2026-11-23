// ViewModels — @MainActor ObservableObject view models for the SymBrain screens.

#if os(macOS)
import Foundation
import AppKit
import SymairaCLIRunner
import SymairaToolKit
import SymairaUpdateCheck

// MARK: - AppUpdateStatus helpers

extension AppUpdateStatus {
    public var isInstalling: Bool {
        if case .installing = self { return true }
        return false
    }
}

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

@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published public var versionInfo: VersionInfo?
    @Published public var updateInfo: String?
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var updateStatus: AppUpdateStatus = .unknown

    public let updateChecker: AppUpdateChecker
    @Published public var autoPrefs: UserDefaultsAutoUpdatePreferenceStore

    private let client: SymBrainClient

    public init(client: SymBrainClient) {
        self.client = client
        let prefs = UserDefaultsAutoUpdatePreferenceStore(keyPrefix: "com.symaira.brain")
        self.autoPrefs = prefs
        self.updateChecker = AppUpdateChecker(
            checker: UpdateChecker(owner: "danieljustus", repo: "symaira-brain"),
            store: UserDefaultsSkippedVersionStore(key: "com.symaira.brain.updateSkippedTag"),
            currentVersion: { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0" },
            autoPrefs: prefs
        )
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

    public func checkForUpdate() async {
        await updateChecker.checkForUpdate(force: true)
        refreshStatusFromChecker()
    }

    public func checkOnLaunchIfEnabled() async {
        await updateChecker.checkOnLaunchIfEnabled()
        refreshStatusFromChecker()
    }

    public func skipUpdate(_ release: ReleaseInfo) {
        updateChecker.skip(release)
        refreshStatusFromChecker()
    }

    public func installUpdate(_ release: ReleaseInfo) async {
        updateStatus = .installing(progress: 0)
        let applier = UpdateApplier(progress: { written, total in
            let pct = total > 0 ? Double(written) / Double(total) : 0
            Task { @MainActor in
                self.updateStatus = .installing(progress: pct)
            }
        })
        do {
            let installedURL = try await applier.applyBundle(release: release)
            // The installed .app is at installedURL. Trigger relaunch.
            updateStatus = .readyToRelaunch
            _ = installedURL
        } catch {
            updateStatus = .error(String(describing: error))
        }
    }

    nonisolated public func relaunchAfterUpdate() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.open(bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - Helpers

    private func refreshStatusFromChecker() {
        updateStatus = updateChecker.status
        switch updateChecker.status {
        case .unknown:
            updateInfo = nil
        case .upToDate:
            updateInfo = "You are up to date"
        case .available(let release):
            updateInfo = "New version available: \(release.tagName)"
        case .skipped(let release):
            updateInfo = "Skipped version \(release.tagName)"
        case .installing(let progress):
            updateInfo = "Installing... \(Int(progress * 100))%"
        case .readyToRelaunch:
            updateInfo = "Update ready — relaunch to apply"
        case .error(let message):
            updateInfo = "Update check failed: \(message)"
        }
    }
}
// MARK: - SyncViewModel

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
    /// True between the user confirming a live (writing) sync and the next
    /// `sync()`. A live sync needs its own confirmation every time: the flag
    /// is used up by the run it allowed, and a change of the dry-run mode
    /// voids it.
    @Published public private(set) var liveSyncArmed = false

    private let client: SymBrainClient

    /// The directory handed to `symbrain sync --project`. Never the app's own
    /// working directory.
    public let projectDirectory: String

    /// - Parameter projectDirectory: where the sync resolves its targets. The
    ///   default is the user's home folder; the app's working directory (`/`
    ///   when launched from Finder) is never used.
    public init(client: SymBrainClient, projectDirectory: String = NSHomeDirectory()) {
        self.client = client
        self.projectDirectory = projectDirectory
    }

    /// True when pressing Sync may run without a confirmation alert: only a
    /// dry-run preview, which writes nothing.
    public var canSyncImmediately: Bool {
        dryRun
    }

    /// Handles a Dry Run toggle change (#148). Entering dry-run mode
    /// refreshes the preview (safe — nothing is written). Leaving dry-run
    /// mode must NOT run a sync: it only clears the stale preview so
    /// results are shown as no longer current. Live syncs happen solely
    /// via Sync, after the confirmation. Either way a pending confirmation
    /// is void.
    public func dryRunChanged(to newValue: Bool) async {
        liveSyncArmed = false
        if newValue {
            await sync()
        } else {
            clearPreview()
        }
    }

    /// Records that the user confirmed the next live sync.
    public func confirmLiveSync() {
        liveSyncArmed = true
    }

    /// Clears the stale preview without touching the filesystem (#148).
    public func clearPreview() {
        syncSummary = nil
        errorMessage = nil
        errorDetail = nil
        isBinaryNotFound = false
    }

    /// Resolves a reported target path for display. The CLI reports paths
    /// under the project directory it was given; a relative one is resolved
    /// against `projectDirectory` so the UI shows the real absolute target.
    public func displayPath(for target: SyncTargetStatus) -> String {
        if target.path.hasPrefix("/") {
            return target.path
        }
        return URL(fileURLWithPath: projectDirectory)
            .appendingPathComponent(target.path)
            .standardizedFileURL
            .path
    }

    /// Runs the sync in the current mode. A live run (dry run off) is refused
    /// unless `confirmLiveSync()` was called since the last run.
    public func sync() async {
        if !dryRun {
            guard liveSyncArmed else { return }
            liveSyncArmed = false
        }
        isLoading = true
        errorMessage = nil
        errorDetail = nil
        isBinaryNotFound = false
        defer { isLoading = false }

        do {
            syncSummary = try await client.sync(dryRun: dryRun, projectDirectory: projectDirectory)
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
#endif
