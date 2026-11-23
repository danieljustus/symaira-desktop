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
/// a network, a real `/Applications` or a real signing identity.
private final class RecordingRunner: UpdateProcessRunner, @unchecked Sendable {
    var teamOutput = "TeamIdentifier=ABCDE12345"
    var verifyStatus: Int32 = 0
    var requirementStatus: Int32 = 0
    /// Extract with the real `ditto` (the release ZIP is made by `ditto`); the
    /// signature tools are always fake.
    var realDitto = false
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
        if launchPath == "/usr/bin/ditto" {
            if realDitto { return try DefaultUpdateProcessRunner().run(launchPath, arguments) }
            let app = URL(fileURLWithPath: arguments[3]).appendingPathComponent("SymDesk.app")
            try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            return (0, "")
        }
        if arguments.contains("-R") { return (requirementStatus, "") }
        if arguments.contains("--verify") { return (verifyStatus, "") }
        if arguments.contains("-dvv") { return (0, teamOutput) }
        return (0, "")
    }
}

private final class RecordingFileSystem: UpdateFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var moved: [(URL, URL)] = []
    private var present: Set<String> = []
    var moves: [(URL, URL)] {
        lock.lock()
        defer { lock.unlock() }
        return moved
    }
    func fileExists(atPath path: String) -> Bool { present.contains(path) }
    func isWritableFile(atPath path: String) -> Bool { true }
    func moveItem(at src: URL, to dst: URL) throws {
        lock.lock()
        moved.append((src, dst))
        present.insert(dst.path)
        lock.unlock()
    }
    func removeItem(at url: URL) throws {}
}

private struct LocalDownloader: UpdateAssetDownloader {
    /// The archive handed back for any URL; a temp ZIP made by the test.
    let archive: URL
    func download(from url: URL) async throws -> URL { archive }
}

private final class CapturingRelauncher: AppRelauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?
    var relaunched: URL? {
        lock.lock()
        defer { lock.unlock() }
        return url
    }
    func relaunch(appURL: URL) {
        lock.lock()
        url = appURL
        lock.unlock()
    }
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
    private var suites: [String] = []
    private var folders: [URL] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        suites = []
        folders = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "desk-update-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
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
        installer: @escaping DeskUpdateModel.Installer = { _ in XCTFail("the installer must not run") }
    ) throws -> DeskUpdateModel {
        let cache = try makeFolder()
        return DeskUpdateModel(
            defaults: defaults ?? makeDefaults(),
            checker: UpdateChecker(
                owner: DeskUpdatePolicy.owner, repo: DeskUpdatePolicy.repo, client: http, cacheDirectory: cache),
            currentVersion: { current }, environment: environment, installer: installer)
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
        let all: [UpdateInstallError] = [
            .appTranslocated, .installLocationNotWritable, .downloadFailed, .extractionFailed,
            .noAppBundleInArchive, .signatureVerificationFailed, .teamIdentifierMismatch, .swapFailed,
        ]
        for error in all {
            let text = DeskUpdateModel.message(for: error)
            XCTAssertGreaterThan(text.count, 40, "\(error)")
        }
        XCTAssertTrue(DeskUpdateModel.message(for: .swapFailed).contains("restored"))
        XCTAssertTrue(DeskUpdateModel.message(for: .teamIdentifierMismatch).contains("not changed"))
    }

    // MARK: - The real installer, with a fixture

    /// A new-publisher archive is discarded by the real `UpdateInstaller`: the
    /// installed app is untouched, nothing is moved, nothing relaunches.
    func testADifferentTeamIsRefusedByTheRealInstallerAndNothingIsReplaced() async throws {
        let runner = RecordingRunner()
        runner.teamOutput = "TeamIdentifier=WRONGTEAM1"
        let fileSystem = RecordingFileSystem()
        let relauncher = CapturingRelauncher()
        let model = try makeModel(
            environment: DeskUpdatePolicyTests.environment(team: "ABCDE12345"),
            installer: { request in
                try await UpdateInstaller.performInstall(
                    downloadURL: request.downloadURL, installedAppURL: request.installedAppURL,
                    expectedTeamIdentifier: request.expectedTeamIdentifier, fileSystem: fileSystem,
                    processRunner: runner, downloader: LocalDownloader(archive: URL(fileURLWithPath: "/dev/null")),
                    relauncher: relauncher, progress: request.progress)
            })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        XCTAssertEqual(model.stage, .failed(.teamIdentifierMismatch))
        XCTAssertTrue(try XCTUnwrap(model.installError).contains("same publisher"))
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertNil(relauncher.relaunched)
    }

    func testAnArchiveSignedByTheRightTeamButWithoutAnAppleAnchorIsRefused() async throws {
        let runner = RecordingRunner()
        runner.requirementStatus = 3
        let fileSystem = RecordingFileSystem()
        let relauncher = CapturingRelauncher()
        let model = try makeModel(
            installer: { request in
                try await UpdateInstaller.performInstall(
                    downloadURL: request.downloadURL, installedAppURL: request.installedAppURL,
                    expectedTeamIdentifier: request.expectedTeamIdentifier, fileSystem: fileSystem,
                    processRunner: runner, downloader: LocalDownloader(archive: URL(fileURLWithPath: "/dev/null")),
                    relauncher: relauncher, progress: request.progress)
            })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.teamIdentifierMismatch))
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertNil(relauncher.relaunched)
    }

    /// The release ZIP is `ditto -c -k --sequesterRsrc --keepParent SymDesk.app`
    /// (`release.yml`, "Package release assets"). Build one the same way, from a
    /// fixture app, and install it with the real `ditto` extraction and the real
    /// file moves, inside a temporary "Applications" folder.
    func testAReleaseShapedZipReplacesTheInstalledAppInATemporaryApplicationsFolder() async throws {
        let root = try makeFolder()
        let applications = root.appending(path: "Applications", directoryHint: .isDirectory)
        let installed = applications.appending(path: "SymDesk.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: installed.appending(path: "Contents"), withIntermediateDirectories: true)
        try "old".write(to: installed.appending(path: "Contents/version"), atomically: true, encoding: .utf8)

        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let fresh = staging.appending(path: "SymDesk.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fresh.appending(path: "Contents"), withIntermediateDirectories: true)
        try "new".write(to: fresh.appending(path: "Contents/version"), atomically: true, encoding: .utf8)
        let zip = root.appending(path: "SymDesk-0.14.0.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", fresh.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)

        let runner = RecordingRunner()
        runner.realDitto = true
        let relauncher = CapturingRelauncher()
        let model = try makeModel(
            environment: DeskUpdatePolicyTests.environment(path: installed.path),
            installer: { request in
                try await UpdateInstaller.performInstall(
                    downloadURL: request.downloadURL, installedAppURL: request.installedAppURL,
                    expectedTeamIdentifier: request.expectedTeamIdentifier, processRunner: runner,
                    downloader: LocalDownloader(archive: zip), relauncher: relauncher, progress: request.progress)
            })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))

        XCTAssertNil(model.installError)
        XCTAssertEqual(model.stage, .succeeded)
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "Contents/version"), encoding: .utf8), "new")
        XCTAssertEqual(relauncher.relaunched?.path, installed.path)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: applications.path)
        XCTAssertEqual(leftovers, ["SymDesk.app"], "no .backup is left behind")
        // The two codesign checks ran against the extracted app, with the team.
        let codesign = runner.calls.filter { $0.first == "/usr/bin/codesign" }
        XCTAssertEqual(codesign.count, 3, "verify, team readout, requirement")
        XCTAssertTrue(codesign.contains { $0.contains("-R") && $0.contains { $0.contains("\"ABCDE12345\"") } })
    }

    func testAZipWithoutAnAppIsRefusedAndTheInstalledAppStays() async throws {
        let root = try makeFolder()
        let applications = root.appending(path: "Applications", directoryHint: .isDirectory)
        let installed = applications.appending(path: "SymDesk.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try "old".write(to: installed.appending(path: "marker"), atomically: true, encoding: .utf8)

        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try "not an app".write(to: staging.appending(path: "README.txt"), atomically: true, encoding: .utf8)
        let zip = root.appending(path: "SymDesk-0.14.0.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", staging.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()

        let runner = RecordingRunner()
        runner.realDitto = true
        let model = try makeModel(
            environment: DeskUpdatePolicyTests.environment(path: installed.path),
            installer: { request in
                try await UpdateInstaller.performInstall(
                    downloadURL: request.downloadURL, installedAppURL: request.installedAppURL,
                    expectedTeamIdentifier: request.expectedTeamIdentifier, processRunner: runner,
                    downloader: LocalDownloader(archive: zip), relauncher: CapturingRelauncher(),
                    progress: request.progress)
            })
        await model.checkForUpdates()
        await model.install(try availableRelease(model))
        XCTAssertEqual(model.stage, .failed(.noAppBundleInArchive))
        XCTAssertEqual(try String(contentsOf: installed.appending(path: "marker"), encoding: .utf8), "old")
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
        XCTAssertEqual(DeskUpdatePolicy.skippedTagKey, "com.symaira.desktop.updateSkippedTag")
        let model = try code("Sources/SymDeskApp/Updates/DeskUpdateModel.swift")
        XCTAssertTrue(model.contains("UpdateInstaller.performInstall"))
        XCTAssertTrue(model.contains("expectedTeamIdentifier: request.expectedTeamIdentifier"))
    }
}
