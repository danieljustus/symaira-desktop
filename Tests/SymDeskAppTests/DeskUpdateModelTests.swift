import SymDeskCore
import SymairaUpdateCheck
import XCTest

@testable import SymDesk

// MARK: - Fixtures

/// A GitHub `releases/latest` answer from a fixture; counts the requests.
private final class StubReleases: UpdateHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let json: String

    init(tag: String = "v0.14.0", assets: [(String, String)]? = nil) {
        let list = assets ?? [
            ("symdesk_0.14.0_darwin_arm64.tar.gz", "https://github.com/danieljustus/symaira-desktop/releases/download/v0.14.0/symdesk_0.14.0_darwin_arm64.tar.gz"),
            ("SymDesk-0.14.0.zip", DeskUpdatePolicyTests.zipURL),
            ("Symaira-Desktop-0.14.0-macos.dmg", DeskUpdatePolicyTests.dmgURL),
        ]
        let items = list.map {
            #"{"name":"\#($0.0)","browser_download_url":"\#($0.1)","size":1}"#
        }.joined(separator: ",")
        json = #"{"draft":false,"prerelease":false,"tag_name":"\#(tag)","html_url":"https://github.com/danieljustus/symaira-desktop/releases/tag/\#(tag)","assets":[\#(items)]}"#
    }

    var requests: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    private func bump() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        bump()
        XCTAssertEqual(
            request.url?.absoluteString, "https://api.github.com/repos/danieljustus/symaira-desktop/releases/latest")
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(json.utf8), response)
    }
}

/// `UpdateInstaller`'s injectable pieces, so the real installer runs without
/// a network, a real `/Applications` or a real signing identity. `ditto` is
/// always the real one (the release ZIP is made by `ditto`); the signature
/// tools are fakes.
private final class RecordingRunner: UpdateProcessRunner, @unchecked Sendable {
    var teamOutput = "TeamIdentifier=ABCDE12345"
    var verifyStatus: Int32 = 0
    var requirementStatus: Int32 = 0
    var gatekeeperStatus: Int32 = 0
    private let lock = NSLock()
    private var recorded: [[String]] = []

    var calls: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ launchPath: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        lock.lock()
        recorded.append([launchPath] + arguments)
        lock.unlock()
        if launchPath == "/usr/bin/ditto" { return try DefaultUpdateProcessRunner().run(launchPath, arguments) }
        if launchPath == "/usr/sbin/spctl" { return (gatekeeperStatus, "") }
        if arguments.contains("-R") { return (requirementStatus, "") }
        if arguments.contains("--verify") { return (verifyStatus, "") }
        if arguments.contains("-dvv") { return (0, teamOutput) }
        return (0, "")
    }
}

/// Serves a local ZIP for the archive and a text for `checksums.txt`.
private struct ChecksumDownloader: UpdateAssetDownloader {
    let archive: URL
    let checksums: String?
    let scratch: URL

    func download(from url: URL) async throws -> URL {
        let target = scratch.appending(path: "download-\(UUID().uuidString)")
        if url.lastPathComponent == "checksums.txt" {
            guard let checksums else { throw UpdateInstallError.downloadFailed }
            try checksums.write(to: target, atomically: true, encoding: .utf8)
        } else {
            try FileManager.default.copyItem(at: archive, to: target)
        }
        return target
    }
}

private final class CapturingRelauncher: AppRelauncher, @unchecked Sendable {
    struct Refused: Error {}
    var fail = false
    private let lock = NSLock()
    private var url: URL?
    var relaunched: URL? {
        lock.lock()
        defer { lock.unlock() }
        return url
    }
    func relaunch(appURL: URL) async throws {
        if fail { throw Refused() }
        lock.withLock { url = appURL }
    }
}

/// Counts how often the app would quit itself.
@MainActor
private final class TerminationCounter {
    private(set) var count = 0
    func terminate() { count += 1 }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DeskUpdateModel.InstallRequest] = []
    var requests: [DeskUpdateModel.InstallRequest] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func add(_ request: DeskUpdateModel.InstallRequest) {
        lock.lock()
        stored.append(request)
        lock.unlock()
    }
}

// MARK: - Tests

/// Check, skip and install for the app (module plan A2.5, section 5), against
/// a fixture release and an injected installer. The user's defaults, the
/// network and `/Applications` are never touched.
@MainActor
final class DeskUpdateModelTests: XCTestCase {
    private var worlds: [IsolatedWorld] = []
    private var folders: [URL] = []

    override func tearDown() {
        for world in worlds { world.cleanUp() }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        worlds = []
        folders = []
        super.tearDown()
    }

    /// A defaults domain named by a path below a throw-away folder: the plist is written there and
    /// not into the real `~/Library/Preferences`, whichever runner executes the test.
    private func makeDefaults() -> UserDefaults {
        guard let world = try? IsolatedWorld() else {
            preconditionFailure("cannot create the isolated folder")
        }
        worlds.append(world)
        return world.defaults()
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "desk-update-model-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private func makeModel(
        current: String = "0.13.3", http: StubReleases = StubReleases(), defaults: UserDefaults? = nil,
        environment: DeskUpdatePolicy.Environment = DeskUpdatePolicyTests.environment(),
        installer: @escaping DeskUpdateModel.Installer = { _ in XCTFail("the installer must not run") },
        terminate: @escaping @MainActor () -> Void = {}
    ) throws -> DeskUpdateModel {
        let cache = try makeFolder()
        return DeskUpdateModel(
            defaults: defaults ?? makeDefaults(),
            checker: UpdateChecker(
                owner: DeskUpdatePolicy.owner, repo: DeskUpdatePolicy.repo, client: http, cacheDirectory: cache),
            currentVersion: { current }, environment: environment, installer: installer, terminate: terminate)
    }

    private func availableRelease(_ model: DeskUpdateModel) throws -> ReleaseInfo {
        guard case .available(let release) = model.status else {
            XCTFail("expected an available release, got \(model.status)")
            throw CancellationError()
        }
        return release
    }

    // MARK: - Check: available, up to date, skipped

    func testANewerReleaseIsAvailableAndAnEqualOneIsUpToDate() async throws {
        let newer = try makeModel(current: "0.13.3")
        XCTAssertEqual(newer.status, .unknown)
        await newer.checkForUpdates()
        let release = try availableRelease(newer)
        XCTAssertEqual(release.tagName, "v0.14.0")
        XCTAssertFalse(newer.isChecking)

        let equal = try makeModel(current: "0.14.0")
        await equal.checkForUpdates()
        XCTAssertEqual(equal.status, .upToDate)

        let ahead = try makeModel(current: "0.15.0")
        await ahead.checkForUpdates()
        XCTAssertEqual(ahead.status, .upToDate)
    }

    func testSkippingAVersionIsRememberedUnderTheDesktopKeyAndForcedChecksOfferItAgain() async throws {
        let defaults = makeDefaults()
        let http = StubReleases()
        let model = try makeModel(http: http, defaults: defaults)
        await model.checkForUpdates()
        let release = try availableRelease(model)

        model.skip(release)
        XCTAssertEqual(model.status, .skipped(release))
        XCTAssertEqual(defaults.string(forKey: "com.symaira.desktop.updateSkippedTag"), "v0.14.0")

        // The launch check respects the skip; "Check for Updates" is a deliberate ask.
        var prefs = UserDefaultsAutoUpdatePreferenceStore(keyPrefix: "com.symaira.desktop", defaults: defaults)
        prefs.autoCheckEnabled = true
        await model.checkOnLaunchIfEnabled()
        XCTAssertEqual(model.status, .skipped(release))
        await model.checkForUpdates()
        XCTAssertEqual(model.status, .available(release))
    }

    func testAFailedCheckIsAnErrorStateNotAnInstall() async throws {
        struct Down: UpdateHTTPClient {
            func data(for request: URLRequest) async throws -> (Data, URLResponse) { throw URLError(.notConnectedToInternet) }
        }
        let model = DeskUpdateModel(
            defaults: makeDefaults(),
            checker: UpdateChecker(
                owner: "danieljustus", repo: "symaira-desktop", client: Down(), cacheDirectory: try makeFolder()),
            currentVersion: { "0.13.3" }, environment: DeskUpdatePolicyTests.environment(),
            installer: { _ in XCTFail("the installer must not run") })
        await model.checkForUpdates()
        guard case .error = model.status else { return XCTFail("expected an error, got \(model.status)") }
    }

    // MARK: - Preference

    func testCheckOnLaunchIsOffByDefaultAndMakesNoRequestUntilSwitchedOn() async throws {
        let defaults = makeDefaults()
        let http = StubReleases()
        let model = try makeModel(http: http, defaults: defaults)
        XCTAssertFalse(model.autoCheckEnabled)
        await model.checkOnLaunchIfEnabled()
        XCTAssertEqual(http.requests, 0, "no network without the user's opt-in")
        XCTAssertEqual(model.status, .unknown)

        model.autoCheckEnabled = true
        XCTAssertTrue(defaults.bool(forKey: "com.symaira.desktop.autoCheckEnabled"))
        await model.checkOnLaunchIfEnabled()
        XCTAssertEqual(http.requests, 1)
        _ = try availableRelease(model)
    }

    // MARK: - Install refused

    func testInstallIsRefusedForAHomebrewManagedAppWithTheBrewCommand() async throws {
        let box = RequestBox()
        let model = try makeModel(
            environment: DeskUpdatePolicyTests.environment(cask: true), installer: { box.add($0) })
        await model.checkForUpdates()
        let release = try availableRelease(model)
        XCTAssertEqual(model.block(for: release), .homebrew)

        await model.install(release)
        XCTAssertTrue(box.requests.isEmpty, "nothing is downloaded or replaced")
        XCTAssertEqual(model.stage, .idle)
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("brew upgrade --cask symdesk-app"))
    }

    func testInstallIsRefusedWithoutARunningTeamOrAnArchive() async throws {
        let box = RequestBox()
        let unsigned = try makeModel(
            environment: DeskUpdatePolicyTests.environment(team: nil), installer: { box.add($0) })
        await unsigned.checkForUpdates()
        await unsigned.install(try availableRelease(unsigned))
        XCTAssertEqual(unsigned.installError, DeskUpdatePolicy.Block.unsigned.note)

        let dmgOnly = try makeModel(
            http: StubReleases(assets: [("Symaira-Desktop-0.14.0-macos.dmg", DeskUpdatePolicyTests.dmgURL)]),
            installer: { box.add($0) })
        await dmgOnly.checkForUpdates()
        await dmgOnly.install(try availableRelease(dmgOnly))
        XCTAssertEqual(dmgOnly.installError, DeskUpdatePolicy.Block.noArchive.note)
        XCTAssertTrue(box.requests.isEmpty)
    }

    // MARK: - Install requests

    func testInstallHandsTheInstallerTheZipThisAppAndItsOwnTeam() async throws {
        let box = RequestBox()
        let model = try makeModel(
            environment: DeskUpdatePolicyTests.environment(team: "M4744F3TAA"),
            installer: { request in
                box.add(request)
                request.progress(.downloading)
            })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        let request = try XCTUnwrap(box.requests.first)
        XCTAssertEqual(box.requests.count, 1)
        XCTAssertEqual(request.downloadURL.absoluteString, DeskUpdatePolicyTests.zipURL)
        XCTAssertEqual(request.installedAppURL.path, "/Applications/SymDesk.app")
        XCTAssertEqual(request.expectedVersion, "0.14.0")
        XCTAssertEqual(request.expectedTeamIdentifier, "M4744F3TAA")
        XCTAssertEqual(model.stage, .succeeded)
        XCTAssertNil(model.installError)
    }

    func testAnInstallerErrorBecomesAnExplainedFailureAndTheStageSaysFailed() async throws {
        let model = try makeModel(installer: { _ in throw UpdateInstallError.signatureVerificationFailed })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.signatureVerificationFailed))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("signature is not valid"))
        XCTAssertFalse(model.isInstalling)
    }

    func testEveryInstallerErrorHasAnExplanationThatSaysWhatHappenedToTheInstalledApp() {
        let backup = "/Applications/SymDesk.app.backup"
        let all: [UpdateInstallError] = [
            .appTranslocated, .installLocationNotWritable, .downloadFailed, .checksumUnavailable, .checksumMismatch,
            .extractionFailed, .unsafeArchive, .noAppBundleInArchive, .multipleAppsInArchive, .bundleIdentityMismatch,
            .signatureVerificationFailed, .teamIdentifierMismatch, .gatekeeperRejected, .swapFailed,
            .rollbackFailed(backupPath: backup),
            .installedAppInvalid(restored: true, backupPath: backup), .installedAppInvalid(restored: false, backupPath: backup),
            .relaunchFailed(restored: true, backupPath: backup), .relaunchFailed(restored: false, backupPath: backup),
        ]
        for error in all {
            XCTAssertGreaterThan(DeskUpdateModel.message(for: error).count, 40, "\(error)")
        }
        XCTAssertTrue(DeskUpdateModel.message(for: .swapFailed).contains("still in place"))
        XCTAssertTrue(DeskUpdateModel.message(for: .teamIdentifierMismatch).contains("not changed"))
        XCTAssertTrue(DeskUpdateModel.message(for: .checksumMismatch).contains("checksum"))
    }

    /// The UI must never claim a recovery that did not happen, and must say where the old app is.
    func testAFailedRecoveryNamesTheBackupAndNeverClaimsARestoredApp() {
        let backup = "/Applications/SymDesk.app.backup"
        let failed: [UpdateInstallError] = [
            .rollbackFailed(backupPath: backup),
            .installedAppInvalid(restored: false, backupPath: backup),
            .relaunchFailed(restored: false, backupPath: backup),
        ]
        for error in failed {
            let text = DeskUpdateModel.message(for: error)
            XCTAssertTrue(text.contains(backup), "\(error)")
            XCTAssertTrue(text.contains("could not be put back"), "\(error)")
            XCTAssertFalse(text.contains("was put back"), "\(error)")
            XCTAssertFalse(text.contains("still in place"), "\(error)")
        }
        for error in [UpdateInstallError.installedAppInvalid(restored: true, backupPath: backup),
                      .relaunchFailed(restored: true, backupPath: backup)] {
            let text = DeskUpdateModel.message(for: error)
            XCTAssertTrue(text.contains("was put back"), "\(error)")
            XCTAssertFalse(text.contains("could not be put back"), "\(error)")
        }
    }

    func testTheAppQuitsOnlyAfterAnInstallThatSucceeded() async throws {
        let counter = TerminationCounter()
        let ok = try makeModel(installer: { _ in }, terminate: { counter.terminate() })
        await ok.checkForUpdates()
        await ok.install(try availableRelease(ok))
        XCTAssertEqual(ok.stage, .succeeded)
        XCTAssertEqual(counter.count, 1)

        let failing = try makeModel(
            installer: { _ in throw UpdateInstallError.relaunchFailed(restored: true, backupPath: "/x.backup") },
            terminate: { counter.terminate() })
        await failing.checkForUpdates()
        await failing.install(try availableRelease(failing))
        XCTAssertEqual(failing.stage, .failed(.relaunchFailed(restored: true, backupPath: "/x.backup")))
        XCTAssertEqual(counter.count, 1, "a failed install does not quit the running app")
        XCTAssertTrue(try XCTUnwrap(failing.installError).contains("did not start"))
    }

    func testARollbackFailureReachesTheUserWithTheBackupPath() async throws {
        let model = try makeModel(installer: { _ in throw UpdateInstallError.rollbackFailed(backupPath: "/Applications/SymDesk.app.backup") })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.rollbackFailed(backupPath: "/Applications/SymDesk.app.backup")))
        let text = try XCTUnwrap(model.installError)
        XCTAssertTrue(text.contains("/Applications/SymDesk.app.backup"))
        XCTAssertFalse(text.contains("still in place"))
    }

    func testThePreferencesOfTheseTestsGoToAFileBelowTheirOwnFolder() throws {
        let world = try IsolatedWorld()
        worlds.append(world)
        let model = try makeModel(defaults: world.defaults())
        model.autoCheckEnabled = true
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: world.defaultsPlist.path), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.defaultsPlist.path), world.defaultsPlist.path)
    }

    // MARK: - The real installer, with a fixture

    private func infoPlist(identifier: String = "com.symaira.desktop", version: String = "0.14.0") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>\(identifier)</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        </dict></plist>
        """
    }

    /// The release ZIP is `ditto -c -k --sequesterRsrc --keepParent SymDesk.app` (`release.yml`,
    /// "Package release assets"): build one the same way from a fixture app.
    private func makeReleaseZip(
        in root: URL, marker: String = "new", identifier: String = "com.symaira.desktop", version: String = "0.14.0"
    ) throws -> URL {
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let fresh = staging.appending(path: "SymDesk.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fresh.appending(path: "Contents"), withIntermediateDirectories: true)
        try marker.write(to: fresh.appending(path: "Contents/version"), atomically: true, encoding: .utf8)
        try infoPlist(identifier: identifier, version: version)
            .write(to: fresh.appending(path: "Contents/Info.plist"), atomically: true, encoding: .utf8)
        let zip = root.appending(path: "SymDesk-0.14.0.zip")
        let result = try DefaultUpdateProcessRunner().run(
            "/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", fresh.path, zip.path])
        XCTAssertEqual(result.status, 0, result.output)
        return zip
    }

    private func installedApp(in root: URL) throws -> (applications: URL, app: URL) {
        let applications = root.appending(path: "Applications", directoryHint: .isDirectory)
        let installed = applications.appending(path: "SymDesk.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: installed.appending(path: "Contents"), withIntermediateDirectories: true)
        try "old".write(to: installed.appending(path: "Contents/version"), atomically: true, encoding: .utf8)
        return (applications, installed)
    }

    private func checksum(of zip: URL) throws -> String {
        "\(try UpdateInstaller.sha256Hex(of: zip))  SymDesk-0.14.0.zip\n"
    }

    /// The model with the real `UpdateInstaller`, fed from local files.
    private func realInstallerModel(
        installed: URL, zip: URL, checksums: String?, scratch: URL, runner: RecordingRunner,
        fileSystem: any UpdateFileSystem = DefaultUpdateFileSystem(), relauncher: CapturingRelauncher,
        team: String = "ABCDE12345", terminate: @escaping @MainActor () -> Void = {}
    ) throws -> DeskUpdateModel {
        try makeModel(
            environment: DeskUpdatePolicyTests.environment(team: team, path: installed.path),
            installer: { request in
                try await UpdateInstaller.performInstall(
                    downloadURL: request.downloadURL, installedAppURL: request.installedAppURL,
                    expectedVersion: request.expectedVersion, expectedTeamIdentifier: request.expectedTeamIdentifier,
                    stagingRoot: scratch, fileSystem: fileSystem, processRunner: runner,
                    downloader: ChecksumDownloader(archive: zip, checksums: checksums, scratch: scratch),
                    relauncher: relauncher, progress: request.progress)
            }, terminate: terminate)
    }

    /// A new-publisher archive is discarded by the real `UpdateInstaller`: the
    /// installed app is untouched, nothing is moved, nothing relaunches.
    func testADifferentTeamIsRefusedByTheRealInstallerAndNothingIsReplaced() async throws {
        let root = try makeFolder()
        let (_, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let runner = RecordingRunner()
        runner.teamOutput = "TeamIdentifier=WRONGTEAM1"
        let relauncher = CapturingRelauncher()
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: try checksum(of: zip), scratch: try makeFolder(),
            runner: runner, relauncher: relauncher)
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        XCTAssertEqual(model.stage, .failed(.teamIdentifierMismatch))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("same publisher"))
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "old")
        XCTAssertNil(relauncher.relaunched)
    }

    func testAnArchiveSignedByTheRightTeamButWithoutAnAppleAnchorIsRefused() async throws {
        let root = try makeFolder()
        let (_, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let runner = RecordingRunner()
        runner.requirementStatus = 3
        let relauncher = CapturingRelauncher()
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: try checksum(of: zip), scratch: try makeFolder(),
            runner: runner, relauncher: relauncher)
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.teamIdentifierMismatch))
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "old")
        XCTAssertNil(relauncher.relaunched)
    }

    func testADownloadThatDoesNotMatchTheReleaseChecksumIsRefusedAndNothingIsRun() async throws {
        let root = try makeFolder()
        let (_, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let runner = RecordingRunner()
        let counter = TerminationCounter()
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: String(repeating: "0", count: 64) + "  SymDesk-0.14.0.zip\n",
            scratch: try makeFolder(), runner: runner, relauncher: CapturingRelauncher(), terminate: { counter.terminate() })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.checksumMismatch))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("does not match the checksum"))
        XCTAssertTrue(runner.calls.isEmpty, "nothing was extracted or checked")
        XCTAssertEqual(counter.count, 0)
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "old")
    }

    func testAReleaseWithoutAChecksumLineIsRefused() async throws {
        let root = try makeFolder()
        let (_, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: nil, scratch: try makeFolder(), runner: RecordingRunner(),
            relauncher: CapturingRelauncher())
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.checksumUnavailable))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("does not list a checksum"))
    }

    /// The release ZIP, its checksum line and the real file moves, inside a temporary "Applications".
    func testAReleaseShapedZipReplacesTheInstalledAppInATemporaryApplicationsFolder() async throws {
        let root = try makeFolder()
        let (applications, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let runner = RecordingRunner()
        let relauncher = CapturingRelauncher()
        let counter = TerminationCounter()
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: try checksum(of: zip), scratch: try makeFolder(),
            runner: runner, relauncher: relauncher, terminate: { counter.terminate() })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        XCTAssertNil(model.installError)
        XCTAssertEqual(model.stage, .succeeded)
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "new")
        XCTAssertEqual(relauncher.relaunched?.path, installed.path)
        XCTAssertEqual(counter.count, 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: applications.path)
        XCTAssertEqual(leftovers, ["SymDesk.app"], "no .backup is left behind")
        // verify, team readout, requirement: once on the staged app and once on the installed one.
        let codesign = runner.calls.filter { $0.first == "/usr/bin/codesign" }
        XCTAssertEqual(codesign.count, 6)
        XCTAssertTrue(codesign.contains { $0.contains("-R") && $0.contains { $0.contains("\"ABCDE12345\"") } })
        XCTAssertEqual(runner.calls.filter { $0.first == "/usr/sbin/spctl" }.count, 2)
    }

    func testALaunchFailureKeepsTheOldAppAndTheRunningAppAndSaysSo() async throws {
        let root = try makeFolder()
        let (applications, installed) = try installedApp(in: root)
        let zip = try makeReleaseZip(in: root)
        let relauncher = CapturingRelauncher()
        relauncher.fail = true
        let counter = TerminationCounter()
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: try checksum(of: zip), scratch: try makeFolder(),
            runner: RecordingRunner(), relauncher: relauncher, terminate: { counter.terminate() })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        XCTAssertEqual(
            model.stage,
            .failed(.relaunchFailed(restored: true, backupPath: applications.appending(path: "SymDesk.app.backup").path)))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("did not start"))
        XCTAssertEqual(counter.count, 0, "the running app is not quit")
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "old")
    }

    func testAZipWithoutAnAppIsRefusedAndTheInstalledAppStays() async throws {
        let root = try makeFolder()
        let (_, installed) = try installedApp(in: root)
        let staging = root.appending(path: "notapp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try "not an app".write(to: staging.appending(path: "README.txt"), atomically: true, encoding: .utf8)
        let zip = root.appending(path: "SymDesk-0.14.0.zip")
        XCTAssertEqual(try DefaultUpdateProcessRunner().run("/usr/bin/ditto", ["-c", "-k", staging.path, zip.path]).status, 0)
        let model = try realInstallerModel(
            installed: installed, zip: zip, checksums: try checksum(of: zip), scratch: try makeFolder(),
            runner: RecordingRunner(), relauncher: CapturingRelauncher())
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.noAppBundleInArchive))
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "old")
    }

    /// Only the failure path: an app that does not exist is never launched, so the test starts nothing.
    func testTheWorkspaceRelauncherThrowsWhenTheAppCannotBeLaunched() async throws {
        let missing = try makeFolder().appending(path: "Missing.app", directoryHint: .isDirectory)
        do {
            try await WorkspaceAppRelauncher().relaunch(appURL: missing)
            XCTFail("a missing app cannot be reported as started")
        } catch {
            // expected
        }
    }

    func testTheRequestCarriesTheRunningAppsOwnTeam() async throws {
        // A request built by the model carries the running app's own team, not a stored one.
        let box = RequestBox()
        let model = try makeModel(environment: DeskUpdatePolicyTests.environment(team: "ZZZZZ99999"), installer: { box.add($0) })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(box.requests.first?.expectedTeamIdentifier, "ZZZZZ99999")
    }

    // MARK: - Boundaries (source guards)

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func code(_ relative: String) throws -> String {
        RecordingIsolationTests.stripComments(
            try String(contentsOf: Self.root.appending(path: relative), encoding: .utf8))
    }

    /// Brain's default `UpdateApplier()` (no install-method check, no cosign)
    /// is not ported: no Desktop file constructs or calls it, and
    /// `SymBrainCore` carries no update code at all.
    func testNoDesktopCodeUsesTheBrainDefaultUpdateApplierAndTheCoreHasNoUpdateCode() throws {
        let fileManager = FileManager.default
        let appSources = Self.root.appending(path: "Sources/SymDeskApp")
        let enumerator = try XCTUnwrap(fileManager.enumerator(at: appSources, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let text = RecordingIsolationTests.stripComments(try String(contentsOf: url, encoding: .utf8))
            XCTAssertFalse(text.contains("UpdateApplier("), "\(url.lastPathComponent) constructs UpdateApplier")
            XCTAssertFalse(text.contains("applyBundle"), "\(url.lastPathComponent) calls applyBundle")
            XCTAssertFalse(
                text.contains("repo: \"symaira-brain\""), "\(url.lastPathComponent) checks the Brain release stream")
        }
        XCTAssertGreaterThan(scanned, 50, "the guard must not pass because it scanned nothing")

        let core = Self.root.appending(path: "brain/Sources/SymBrainCore")
        let coreFiles = try XCTUnwrap(fileManager.enumerator(at: core, includingPropertiesForKeys: nil))
        var coreScanned = 0
        for case let url as URL in coreFiles where url.pathExtension == "swift" {
            coreScanned += 1
            let text = RecordingIsolationTests.stripComments(try String(contentsOf: url, encoding: .utf8))
            for token in ["UpdateChecker", "UpdateApplier", "AppUpdateChecker", "SymairaUpdateCheck"] {
                XCTAssertFalse(text.contains(token), "\(url.lastPathComponent) names \(token)")
            }
        }
        XCTAssertGreaterThan(coreScanned, 5)
    }

    func testTheUpdateWiringUsesTheDesktopStreamAndPrefixAndTheDesktopInstaller() throws {
        XCTAssertEqual(DeskUpdatePolicy.owner, "danieljustus")
        XCTAssertEqual(DeskUpdatePolicy.repo, "symaira-desktop")
        XCTAssertEqual(DeskUpdatePolicy.preferencePrefix, "com.symaira.desktop")
        // The identifier an update must carry is the one the Mac target is built with.
        XCTAssertEqual(DeskUpdatePolicy.bundleIdentifier, "com.symaira.desktop")
        let project = try String(contentsOf: Self.root.appending(path: "project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER: \(DeskUpdatePolicy.bundleIdentifier)\n"))
        XCTAssertEqual(DeskUpdatePolicy.skippedTagKey, "com.symaira.desktop.updateSkippedTag")
        let model = try code("Sources/SymDeskApp/Updates/DeskUpdateModel.swift")
        XCTAssertTrue(model.contains("UpdateInstaller.performInstall"))
        XCTAssertTrue(model.contains("expectedTeamIdentifier: request.expectedTeamIdentifier"))
        XCTAssertTrue(model.contains("expectedVersion: request.expectedVersion"))
        XCTAssertTrue(model.contains("relauncher: WorkspaceAppRelauncher()"))
        XCTAssertFalse(model.contains("exit("), "the app quits through the normal shutdown path")
    }
}
