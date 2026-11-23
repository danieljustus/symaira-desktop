import AppKit
import Foundation
import SymDeskCore
import SymairaUpdateCheck

/// The Settings ▸ General ▸ Updates state: check, skip and install for the
/// Symaira Desktop app. Checking and skipping are CoreKit's
/// `AppUpdateChecker`; installing is `UpdateInstaller` (translocation guard,
/// writable location, SHA-256 from the release's `checksums.txt`, archive and
/// bundle identity, code signature, Team ID, Gatekeeper, verified swap with
/// rollback, confirmed relaunch), after `DeskUpdatePolicy` has decided the
/// release may be installed at all.
///
/// Nothing here starts on its own except `checkOnLaunchIfEnabled`, which does
/// nothing unless the user switched "Check on Launch" on (default off).
@MainActor
final class DeskUpdateModel: ObservableObject {
    static let shared = DeskUpdateModel()

    /// One install request, as the installer closure receives it.
    struct InstallRequest: Sendable {
        let downloadURL: URL
        let installedAppURL: URL
        let expectedVersion: String
        let expectedTeamIdentifier: String
        let progress: @Sendable (InstallStage) -> Void
    }

    typealias Installer = @Sendable (InstallRequest) async throws -> Void

    @Published private(set) var status: AppUpdateStatus = .unknown
    @Published private(set) var stage: InstallStage = .idle
    @Published private(set) var isChecking = false
    /// Set when an install was refused or failed; the reason and next step.
    @Published private(set) var installError: String?

    let checker: AppUpdateChecker
    private let preferences: UserDefaultsAutoUpdatePreferenceStore
    private let environment: DeskUpdatePolicy.Environment
    private let installer: Installer
    /// Quits this app after a confirmed relaunch; the normal shutdown path, not `exit`.
    private let terminate: @MainActor () -> Void

    init(
        defaults: UserDefaults = .standard,
        checker: UpdateChecker = UpdateChecker(owner: DeskUpdatePolicy.owner, repo: DeskUpdatePolicy.repo),
        currentVersion: @escaping () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        },
        environment: DeskUpdatePolicy.Environment = .live(),
        installer: @escaping Installer = DeskUpdateModel.liveInstaller,
        terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    ) {
        let prefs = UserDefaultsAutoUpdatePreferenceStore(
            keyPrefix: DeskUpdatePolicy.preferencePrefix, defaults: defaults)
        preferences = prefs
        self.environment = environment
        self.installer = installer
        self.terminate = terminate
        self.checker = AppUpdateChecker(
            checker: checker,
            store: UserDefaultsSkippedVersionStore(key: DeskUpdatePolicy.skippedTagKey, defaults: defaults),
            currentVersion: currentVersion,
            autoPrefs: prefs)
    }

    /// The real installer. Its relaunch step starts the new app through
    /// `NSWorkspace` and returns only once it is running; the model then quits
    /// this app normally.
    static let liveInstaller: Installer = { request in
        try await UpdateInstaller.performInstall(
            downloadURL: request.downloadURL,
            installedAppURL: request.installedAppURL,
            expectedVersion: request.expectedVersion,
            expectedTeamIdentifier: request.expectedTeamIdentifier,
            relauncher: WorkspaceAppRelauncher(),
            progress: request.progress)
    }

    // MARK: - Preference

    var autoCheckEnabled: Bool {
        get { preferences.autoCheckEnabled }
        set {
            var prefs = preferences
            prefs.autoCheckEnabled = newValue
            objectWillChange.send()
        }
    }

    // MARK: - Check and skip

    func checkForUpdates() async {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        installError = nil
        defer { isChecking = false }
        await checker.checkForUpdate(force: true)
        status = checker.status
    }

    func checkOnLaunchIfEnabled() async {
        guard preferences.autoCheckEnabled else { return }
        await checker.checkOnLaunchIfEnabled()
        status = checker.status
    }

    func skip(_ release: ReleaseInfo) {
        checker.skip(release)
        status = checker.status
    }

    // MARK: - Install

    var isInstalling: Bool {
        switch stage {
        case .downloading, .verifying, .swapping, .relaunching: true
        case .idle, .succeeded, .failed: false
        }
    }

    /// Why Install is not offered for this release, or nil when it is.
    func block(for release: ReleaseInfo) -> DeskUpdatePolicy.Block? {
        DeskUpdatePolicy.block(for: release, in: environment)
    }

    func install(_ release: ReleaseInfo) async {
        guard !isInstalling else { return }
        installError = nil
        if let block = block(for: release) {
            installError = block.note
            return
        }
        // `block` returned nil, so both exist; a nil here is still a refusal,
        // never an install without a publisher to compare against.
        guard case .archive(let url) = DeskUpdatePolicy.installAsset(in: release),
            let version = DeskUpdatePolicy.version(fromTag: release.tagName),
            let team = environment.teamIdentifier()
        else {
            installError = DeskUpdatePolicy.Block.unsigned.note
            return
        }
        stage = .downloading
        let request = InstallRequest(
            downloadURL: url, installedAppURL: environment.appURL, expectedVersion: version,
            expectedTeamIdentifier: team,
            progress: { [weak self] newStage in Task { @MainActor in self?.stage = newStage } })
        do {
            try await installer(request)
            stage = .succeeded
            terminate()
        } catch let error as UpdateInstallError {
            stage = .failed(error)
            installError = Self.message(for: error)
        } catch {
            stage = .failed(.downloadFailed)
            installError = Self.message(for: .downloadFailed)
        }
    }

    static func message(for error: UpdateInstallError) -> String {
        switch error {
        case .appTranslocated:
            DeskUpdatePolicy.Block.translocated.note
        case .installLocationNotWritable:
            "The folder that holds the app is not writable for this account. Nothing was changed. "
                + "Install the release from the download page."
        case .downloadFailed:
            "The update could not be downloaded. Nothing was changed. Check the connection and try again."
        case .checksumUnavailable:
            "The release does not list a checksum for its app archive, so the download cannot be checked. "
                + "It was discarded and nothing was changed. Install the release from the download page."
        case .checksumMismatch:
            "The downloaded archive does not match the checksum the release lists. "
                + "It was discarded and nothing was changed."
        case .extractionFailed:
            "The downloaded archive could not be unpacked. Nothing was changed."
        case .unsafeArchive:
            "The downloaded archive holds files outside the app or links that leave it. "
                + "It was discarded and nothing was changed."
        case .noAppBundleInArchive:
            "The downloaded archive does not contain the app. Nothing was changed."
        case .multipleAppsInArchive:
            "The downloaded archive contains more than one app. It was discarded and nothing was changed."
        case .bundleIdentityMismatch:
            "The downloaded app is not Symaira Desktop in the version of this release. "
                + "It was discarded and the installed app was not changed."
        case .signatureVerificationFailed:
            "The downloaded app's signature is not valid. It was discarded and the installed app was not changed."
        case .teamIdentifierMismatch:
            "The downloaded app is not signed by the same publisher as this app. "
                + "It was discarded and the installed app was not changed."
        case .gatekeeperRejected:
            "macOS (Gatekeeper) does not accept the downloaded app. "
                + "It was discarded and the installed app was not changed."
        case .swapFailed:
            "The new app could not be put in place. The previous app is still in place."
        case .rollbackFailed(let backupPath):
            "The new app could not be put in place and the previous app could not be put back. "
                + "The previous app is at \(backupPath). Move it to the Applications folder as SymDesk.app."
        case .installedAppInvalid(let restored, let backupPath):
            restored
                ? "The new app failed its check after it was put in place. The previous app was put back."
                : "The new app failed its check after it was put in place, and the previous app could not be "
                    + "put back. The previous app is at \(backupPath). Move it to the Applications folder as SymDesk.app."
        case .relaunchFailed(let restored, let backupPath):
            restored
                ? "The new app did not start. The previous app was put back and keeps running."
                : "The new app did not start, and the previous app could not be put back. "
                    + "The previous app is at \(backupPath). Move it to the Applications folder as SymDesk.app."
        }
    }

    /// What the stage line says while an install runs.
    static func progressText(for stage: InstallStage) -> String? {
        switch stage {
        case .downloading: "Downloading the update…"
        case .verifying: "Checking the download, signature and publisher…"
        case .swapping: "Replacing the app…"
        case .relaunching, .succeeded: "Restarting Symaira Desktop…"
        case .idle, .failed: nil
        }
    }
}

/// Starts the new app through `NSWorkspace` and reports success only when a
/// process exists and is still alive shortly after, so the installer keeps the
/// backup and rolls back when the launch fails.
struct WorkspaceAppRelauncher: AppRelauncher {
    struct NotStarted: Error, Equatable {}

    func relaunch(appURL: URL) async throws {
        let processIdentifier = try await Self.open(appURL)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let alive = await MainActor.run {
            NSRunningApplication(processIdentifier: processIdentifier).map { !$0.isTerminated } ?? false
        }
        guard alive else { throw NotStarted() }
    }

    @MainActor
    private static func open(_ appURL: URL) async throws -> pid_t {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        let application = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        return application.processIdentifier
    }
}
