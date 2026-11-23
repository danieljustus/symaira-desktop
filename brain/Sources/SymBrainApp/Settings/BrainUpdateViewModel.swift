import AppKit
import SymairaUpdateCheck

extension AppUpdateStatus {
    var isInstalling: Bool {
        if case .installing = self { return true }
        return false
    }
}

/// The update state of the OLD Symaira Brain app (retired in A5a). It was
/// `SettingsViewModel`'s update half in `SymBrainCore`; it lives in this app
/// target now so the Desktop app, which links `SymBrainCore`, carries no
/// Brain update code. The Desktop app updates through `DeskUpdateModel`
/// (`Sources/SymDeskApp/Shell`), which installs with `UpdateInstaller` and
/// refuses a Homebrew-managed app. This model is unchanged behaviour for the
/// old app: it still installs with `UpdateApplier`'s defaults (no install
/// method check, no cosign) and must not be reused for anything new.
@MainActor
final class BrainUpdateViewModel: ObservableObject {
    @Published var updateInfo: String?
    @Published var updateStatus: AppUpdateStatus = .unknown

    let updateChecker: AppUpdateChecker
    @Published var autoPrefs: UserDefaultsAutoUpdatePreferenceStore

    init() {
        let prefs = UserDefaultsAutoUpdatePreferenceStore(keyPrefix: "com.symaira.brain")
        self.autoPrefs = prefs
        self.updateChecker = AppUpdateChecker(
            checker: UpdateChecker(owner: "danieljustus", repo: "symaira-brain"),
            store: UserDefaultsSkippedVersionStore(key: "com.symaira.brain.updateSkippedTag"),
            currentVersion: { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0" },
            autoPrefs: prefs
        )
    }

    func checkForUpdate() async {
        await updateChecker.checkForUpdate(force: true)
        refreshStatusFromChecker()
    }

    func checkOnLaunchIfEnabled() async {
        await updateChecker.checkOnLaunchIfEnabled()
        refreshStatusFromChecker()
    }

    func skipUpdate(_ release: ReleaseInfo) {
        updateChecker.skip(release)
        refreshStatusFromChecker()
    }

    func installUpdate(_ release: ReleaseInfo) async {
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

    nonisolated func relaunchAfterUpdate() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.open(bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApplication.shared.terminate(nil)
            }
        }
    }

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
