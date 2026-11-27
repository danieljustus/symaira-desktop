import XCTest

@testable import SymDeskCore

/// The in-app update path of `UpdateInstaller` (A2.5 and its review): checksum, archive and
/// bundle identity, signature, Gatekeeper, verified swap, rollback, confirmed relaunch. `ditto`
/// is real and works on real ZIP files built in a temporary folder; the signature tools are
/// fixtures and the moves of the "installed" app are scripted, except where a test says it uses
/// the real file system inside a temporary Applications folder.
final class UpdateInstallerTests: InstallerTestCase {
    private let installedURL = URL(fileURLWithPath: "/Applications/Symaira.app")

    private func goodZip() throws -> (zip: URL, checksums: String) {
        let zip = try writeZip(TestZip.app())
        return (zip, try checksumLine(for: zip))
    }

    // MARK: - Before anything is downloaded

    func testFixtureUsesTheShippedArchiveName() {
        XCTAssertEqual(assetName, "Symaira-\(version).zip")
    }

    func testADownloadedAppWithTheOldBundleIDIsRejected() async throws {
        let zip = try writeZip(TestZip.app("Symaira.app", identifier: "com.symaira.desktop", version: version))
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip),
                          installedAppURL: installedURL, fileSystem: fileSystem, runner: FixtureRunner())
        }
        XCTAssertEqual(error, .bundleIdentityMismatch)
        XCTAssertTrue(fileSystem.moves.isEmpty, "no old-identity build is ever swapped in")
    }

    func testTranslocatedAppAbortsBeforeDownload() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        let error = await installError {
            try await run(
                zip: zip, checksums: sums,
                installedAppURL: URL(fileURLWithPath: "/private/var/folders/xy/AppTranslocation/abc/d.app/SymDesk.app"),
                runner: runner)
        }
        XCTAssertEqual(error, .appTranslocated)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testNonWritableInstallLocationAborts() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        fileSystem.writable = false
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: FixtureRunner())
        }
        XCTAssertEqual(error, .installLocationNotWritable)
    }

    func testMalformedExpectedTeamIsRefusedBeforeAnythingIsRun() async throws {
        let (zip, sums) = try goodZip()
        for badTeam in ["abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE\" or 1=1", "", "ABCDE 2345"] {
            let runner = FixtureRunner()
            let fileSystem = ScriptedFileSystem(installed: installedURL)
            let error = await installError {
                try await UpdateInstaller.performInstall(
                    downloadURL: downloadURL, installedAppURL: installedURL, expectedVersion: version,
                    expectedTeamIdentifier: badTeam, stagingRoot: try folder("staging"), fileSystem: fileSystem,
                    processRunner: runner, downloader: LocalDownloader(zip: zip, checksums: sums, root: root),
                    relauncher: RecordingRelauncher())
            }
            XCTAssertEqual(error, .teamIdentifierMismatch, badTeam)
            XCTAssertTrue(runner.calls.isEmpty, badTeam)
            XCTAssertTrue(fileSystem.moves.isEmpty, badTeam)
        }
    }

    func testAnAssetThatIsNotTheArchiveOfThisVersionIsRefused() async throws {
        let (zip, sums) = try goodZip()
        let error = await installError {
            try await UpdateInstaller.performInstall(
                downloadURL: URL(string: "https://github.com/danieljustus/symaira-desktop/releases/download/v0.14.0/SymDesk-0.13.3.zip")!,
                installedAppURL: installedURL, expectedVersion: version, expectedTeamIdentifier: team,
                stagingRoot: try folder("staging"), fileSystem: ScriptedFileSystem(installed: installedURL),
                processRunner: FixtureRunner(), downloader: LocalDownloader(zip: zip, checksums: sums, root: root),
                relauncher: RecordingRelauncher())
        }
        XCTAssertEqual(error, .downloadFailed)
    }

    // MARK: - Checksum

    func testAChecksumMismatchDiscardsTheDownloadBeforeAnythingIsExtracted() async throws {
        let zip = try writeZip(TestZip.app())
        let wrong = String(repeating: "0", count: 64) + "  \(assetName)\n"
        let runner = FixtureRunner()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let staging = try folder("staging")
        let error = await installError {
            try await run(zip: zip, checksums: wrong, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner, staging: staging)
        }
        XCTAssertEqual(error, .checksumMismatch)
        XCTAssertTrue(runner.calls.isEmpty, "no ditto, no codesign: nothing was extracted or checked")
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [], "the staging folder is gone")
    }

    func testBytesThatDifferFromTheManifestAreRefusedEvenWhenTheManifestIsForAnotherFile() async throws {
        let listed = try writeZip(TestZip.app(), as: "listed.zip")
        let served = try writeZip(TestZip.app() + [.file("SymDesk.app/Contents/extra", "x")], as: "served.zip")
        let runner = FixtureRunner()
        let error = await installError {
            try await run(zip: served, checksums: try checksumLine(for: listed), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner)
        }
        XCTAssertEqual(error, .checksumMismatch)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testAMissingOrUnusableManifestRefusesTheInstall() async throws {
        let zip = try writeZip(TestZip.app())
        let digest = try UpdateInstaller.sha256Hex(of: zip)
        let cases: [(String, String?)] = [
            ("no checksums.txt at all", nil),
            ("no line for the app ZIP", "\(digest)  Symaira-0.14.0-macos.dmg\n"),
            ("a line for another version", "\(digest)  SymDesk-0.13.3.zip\n"),
            ("an empty file", ""),
            ("a short digest", "\(digest.prefix(63))  \(assetName)\n"),
            ("an upper-case digest", "\(digest.uppercased())  \(assetName)\n"),
            ("one space only", "\(digest) \(assetName)\n"),
            ("a binary-mode marker", "\(digest) *\(assetName)\n"),
            ("two lines for the ZIP", "\(digest)  \(assetName)\n\(digest)  \(assetName)\n"),
            ("two different lines for the ZIP", "\(digest)  \(assetName)\n\(String(repeating: "a", count: 64))  \(assetName)\n"),
        ]
        for (label, text) in cases {
            let runner = FixtureRunner()
            let error = await installError {
                try await run(zip: zip, checksums: text, installedAppURL: installedURL,
                              fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner)
            }
            XCTAssertEqual(error, .checksumUnavailable, label)
            XCTAssertTrue(runner.calls.isEmpty, label)
        }
    }

    func testTheExactManifestLineAmongOtherLinesIsAccepted() async throws {
        let zip = try writeZip(TestZip.app())
        let digest = try UpdateInstaller.sha256Hex(of: zip)
        let text = "\(String(repeating: "b", count: 64))  symaira-desktop_0.14.0_darwin_arm64.tar.gz\r\n\(digest)  \(assetName)\n"
        XCTAssertEqual(UpdateInstaller.expectedDigest(inChecksums: text, assetName: assetName), digest)
        XCTAssertNil(UpdateInstaller.expectedDigest(inChecksums: text, assetName: "SymDesk-0.14.1.zip"))
    }

    // MARK: - Archive and bundle identity

    func testAnAppWithAnotherBundleIdentifierIsRefusedAndNothingIsMoved() async throws {
        let zip = try writeZip(TestZip.app(identifier: "com.example.other"))
        let runner = FixtureRunner()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                          fileSystem: fileSystem, runner: runner)
        }
        XCTAssertEqual(error, .bundleIdentityMismatch)
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertFalse(runner.ran("/usr/bin/codesign"), "identity is judged before the signature tools run")
    }

    func testAnAppOfAnotherVersionThanTheReleaseIsRefused() async throws {
        for wrong in ["0.13.3", "0.14.1", "0.14.0-rc1", ""] {
            let zip = try writeZip(TestZip.app(version: wrong), as: "v-\(wrong).zip")
            let fileSystem = ScriptedFileSystem(installed: installedURL)
            let error = await installError {
                try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                              fileSystem: fileSystem, runner: FixtureRunner())
            }
            XCTAssertEqual(error, .bundleIdentityMismatch, "version '\(wrong)'")
            XCTAssertTrue(fileSystem.moves.isEmpty)
        }
    }

    func testAnArchiveWithTwoAppsIsRefusedBeforeExtraction() async throws {
        let zip = try writeZip(TestZip.app("SymDesk.app") + TestZip.app("Other.app"))
        let runner = FixtureRunner()
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner)
        }
        XCTAssertEqual(error, .multipleAppsInArchive)
        XCTAssertFalse(runner.ran("/usr/bin/ditto"))
        // The same name in another case would overwrite on a case-insensitive volume.
        let cased = try writeZip(TestZip.app("SymDesk.app") + TestZip.app("symdesk.app"), as: "cased.zip")
        let error2 = await installError {
            try await run(zip: cased, checksums: try checksumLine(for: cased), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(error2, .multipleAppsInArchive)
    }

    func testAnArchiveWithAnythingBesideTheAppIsRefused() async throws {
        let zip = try writeZip(TestZip.app() + [.file("README.txt", "hello")])
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(error, .unsafeArchive)
    }

    func testAnArchiveWithoutAnAppOrWithoutContentIsRefused() async throws {
        let noApp = try writeZip([.file("README.txt", "not an app")], as: "noapp.zip")
        let e1 = await installError {
            try await run(zip: noApp, checksums: try checksumLine(for: noApp), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(e1, .noAppBundleInArchive)
        let empty = try writeZip([], as: "empty.zip")
        let e2 = await installError {
            try await run(zip: empty, checksums: try checksumLine(for: empty), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(e2, .noAppBundleInArchive)
        let garbage = root.appendingPathComponent("garbage.zip")
        try Data("this is not a zip".utf8).write(to: garbage)
        let e3 = await installError {
            try await run(zip: garbage, checksums: try checksumLine(for: garbage), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(e3, .extractionFailed)
    }

    // MARK: - Hostile archives

    /// Names that leave the app or the staging folder never reach `ditto`, and nothing is written
    /// at the place they point to.
    func testPathEscapesInTheArchiveAreRefusedBeforeExtraction() async throws {
        let sentinel = root.appendingPathComponent("escaped.txt")
        let hostile: [(String, [TestZipEntry])] = [
            ("parent directory", TestZip.app() + [.file("../escaped.txt", "x")]),
            ("parent inside the app", TestZip.app() + [.file("SymDesk.app/../../escaped.txt", "x")]),
            ("absolute path", TestZip.app() + [.file(sentinel.path, "x")]),
            ("backslash", TestZip.app() + [.file("SymDesk.app\\..\\escaped.txt", "x")]),
            ("dot component", TestZip.app() + [.file("SymDesk.app/./Contents/x", "x")]),
            ("resource folder escape", TestZip.app() + [.file("__MACOSX/../escaped.txt", "x")]),
        ]
        for (label, entries) in hostile {
            let zip = try writeZip(entries, as: "hostile.zip")
            let runner = FixtureRunner()
            let fileSystem = ScriptedFileSystem(installed: installedURL)
            let error = await installError {
                try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                              fileSystem: fileSystem, runner: runner)
            }
            XCTAssertEqual(error, .unsafeArchive, label)
            XCTAssertFalse(runner.ran("/usr/bin/ditto"), label)
            XCTAssertTrue(fileSystem.moves.isEmpty, label)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), label)
        }
    }

    func testAnAppThatIsItselfASymlinkIsRefused() async throws {
        let zip = try writeZip([.symlink("SymDesk.app", to: "/Applications/Safari.app")])
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                          fileSystem: ScriptedFileSystem(installed: installedURL), runner: FixtureRunner())
        }
        XCTAssertEqual(error, .unsafeArchive)
    }

    /// A link inside the app that points out of it is extracted by `ditto` and then found by the
    /// tree check: the installer never moves such an app.
    func testSymlinksThatLeaveTheAppAreRefusedAfterExtraction() async throws {
        let links: [(String, String)] = [
            ("absolute", "/etc"),
            ("up and out", "../../.."),
            ("up and out by name", "../../../../../etc/passwd"),
            ("the staging folder", "../.."),
        ]
        for (label, target) in links {
            let zip = try writeZip(TestZip.app() + [.symlink("SymDesk.app/Contents/Resources", to: target)], as: "link.zip")
            let runner = FixtureRunner()
            let fileSystem = ScriptedFileSystem(installed: installedURL)
            let error = await installError {
                try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installedURL,
                              fileSystem: fileSystem, runner: runner)
            }
            XCTAssertEqual(error, .unsafeArchive, label)
            XCTAssertTrue(runner.ran("/usr/bin/ditto"), "\(label): the archive names were fine; the link is what is refused")
            XCTAssertFalse(runner.ran("/usr/bin/codesign"), label)
            XCTAssertTrue(fileSystem.moves.isEmpty, label)
        }
    }

    func testTheTreeCheckAcceptsLinksThatStayInsideTheApp() throws {
        let extract = try folder("extract")
        let app = extract.appendingPathComponent("SymDesk.app")
        let versions = app.appendingPathComponent("Contents/Frameworks/X.framework/Versions")
        try FileManager.default.createDirectory(at: versions.appendingPathComponent("A"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: versions.appendingPathComponent("Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(
            atPath: app.appendingPathComponent("Contents/Frameworks/X.framework/X").path, withDestinationPath: "Versions/Current/X")
        XCTAssertNil(UpdateInstaller.firstUnsafeEntry(in: app))
        let found = try UpdateInstaller.inspectExtractedTree(extractDir: extract)
        XCTAssertEqual(found.lastPathComponent, "SymDesk.app")
    }

    func testTheTreeCheckRefusesALinkThatPointsOutOfTheApp() throws {
        let extract = try folder("extract2")
        let outside = try folder("outside")
        let app = extract.appendingPathComponent("SymDesk.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent("Contents/hop").path, withDestinationPath: "../../../outside")
        XCTAssertNotNil(outside)
        XCTAssertThrowsError(try UpdateInstaller.inspectExtractedTree(extractDir: extract)) {
            XCTAssertEqual($0 as? UpdateInstallError, .unsafeArchive)
        }
    }

    func testTheTreeCheckRefusesSpecialFiles() throws {
        let extract = try folder("extract3")
        let app = extract.appendingPathComponent("SymDesk.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(app.appendingPathComponent("pipe").path, 0o600), 0)
        XCTAssertThrowsError(try UpdateInstaller.inspectExtractedTree(extractDir: extract)) {
            XCTAssertEqual($0 as? UpdateInstallError, .unsafeArchive)
        }
    }

    // MARK: - Signature, publisher, Gatekeeper

    func testSignatureVerificationFailureAbortsWithoutSwap() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        runner.verifyStatus = 1
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let error = await installError { try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner) }
        XCTAssertEqual(error, .signatureVerificationFailed)
        XCTAssertTrue(fileSystem.moves.isEmpty)
    }

    func testTeamIdentifierMismatchAbortsWithoutSwap() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        runner.teamIdentifierOutput = "TeamIdentifier=WRONGTEAM1"
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let error = await installError { try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner) }
        XCTAssertEqual(error, .teamIdentifierMismatch)
        XCTAssertTrue(fileSystem.moves.isEmpty)
    }

    func testPublisherRequirementFailureAbortsWithoutSwap() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        runner.requirementStatus = 3
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let relauncher = RecordingRelauncher()
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner, relauncher: relauncher)
        }
        XCTAssertEqual(error, .teamIdentifierMismatch)
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertNil(relauncher.relaunched)
    }

    func testGatekeeperRejectionAbortsWithoutSwap() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        runner.gatekeeperStatus = 3
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let error = await installError { try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner) }
        XCTAssertEqual(error, .gatekeeperRejected)
        XCTAssertTrue(fileSystem.moves.isEmpty)
        XCTAssertTrue(runner.calls.contains { $0.first == "/usr/sbin/spctl" && $0.contains("--assess") && $0.contains("execute") })
    }

    func testRequirementNamesAnAppleAnchorAndTheExpectedTeam() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        try await run(zip: zip, checksums: sums, installedAppURL: installedURL,
                      fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner)
        let call = try XCTUnwrap(runner.calls.first { $0.contains("-R") })
        let requirement = try XCTUnwrap(call.drop { $0 != "-R" }.dropFirst().first)
        XCTAssertEqual(requirement, "=anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        XCTAssertTrue(call.contains("--verify"))
    }

    func testExtractionFailureAborts() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        runner.dittoStatus = 1
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner)
        }
        XCTAssertEqual(error, .extractionFailed)
    }

    func testDownloadFailureAbortsBeforeExtraction() async throws {
        struct Failing: UpdateAssetDownloader {
            func download(from url: URL) async throws -> URL { throw UpdateInstallError.downloadFailed }
        }
        let runner = FixtureRunner()
        let error = await installError {
            try await UpdateInstaller.performInstall(
                downloadURL: downloadURL, installedAppURL: installedURL, expectedVersion: version,
                expectedTeamIdentifier: team, stagingRoot: try folder("staging"),
                fileSystem: ScriptedFileSystem(installed: installedURL), processRunner: runner, downloader: Failing())
        }
        XCTAssertEqual(error, .downloadFailed)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    // MARK: - Swap, verification of the destination, rollback

    func testSuccessfulInstallVerifiesTheStagedAndTheInstalledAppAndDeletesTheBackupOnlyAfterTheLaunch() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let relauncher = RecordingRelauncher()
        relauncher.log = fileSystem.log
        let collector = StageCollector()
        try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner,
                      relauncher: relauncher, progress: { collector.record($0) })

        XCTAssertEqual(collector.stages, [.downloading, .verifying, .swapping, .relaunching, .succeeded])
        XCTAssertEqual(fileSystem.moves.count, 2)
        XCTAssertEqual(fileSystem.moves[0].src, installedURL)
        XCTAssertEqual(fileSystem.moves[0].dst.lastPathComponent, "Symaira.app.backup")
        XCTAssertEqual(fileSystem.moves[1].dst, installedURL)
        XCTAssertEqual(relauncher.relaunched, installedURL)
        // The staged app is verified before the swap, the installed one after it: two full passes.
        XCTAssertEqual(runner.calls.filter { $0.first == "/usr/sbin/spctl" }.count, 2)
        XCTAssertEqual(runner.calls.filter { $0.first == "/usr/bin/codesign" && $0.contains("-R") }.count, 2)
        XCTAssertEqual(runner.calls.last { $0.first == "/usr/sbin/spctl" }?.last, installedURL.path)
        XCTAssertEqual(
            fileSystem.log.events,
            ["move Symaira.app -> Symaira.app.backup", "move SymDesk.app -> Symaira.app", "relaunch", "remove Symaira.app.backup"])
    }

    func testTheStagedAppThatIsVerifiedIsTheOneThatIsMoved() async throws {
        let (zip, sums) = try goodZip()
        let runner = FixtureRunner()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: runner)
        let verified = try XCTUnwrap(runner.calls.first { $0.first == "/usr/sbin/spctl" }?.last)
        XCTAssertEqual(fileSystem.moves[1].src.path, verified)
    }

    func testSwapFailureRollsBackAndSaysSo() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        fileSystem.failingMoves = [2]
        let relauncher = RecordingRelauncher()
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem,
                          runner: FixtureRunner(), relauncher: relauncher)
        }
        XCTAssertEqual(error, .swapFailed)
        // installed -> backup, extracted -> installed (fails), backup -> installed (rollback)
        XCTAssertEqual(fileSystem.moves.count, 3)
        XCTAssertEqual(fileSystem.moves[2].src.lastPathComponent, "Symaira.app.backup")
        XCTAssertEqual(fileSystem.moves[2].dst, installedURL)
        XCTAssertTrue(fileSystem.fileExists(atPath: installedURL.path), "the previous app is back")
        XCTAssertNil(relauncher.relaunched)
    }

    func testAFailedRollbackIsReportedWithTheBackupLocationAndTheBackupIsKept() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        fileSystem.failingMoves = [2, 3]
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: FixtureRunner())
        }
        XCTAssertEqual(error, .rollbackFailed(backupPath: "/Applications/Symaira.app.backup"))
        XCTAssertFalse(fileSystem.fileExists(atPath: installedURL.path))
        XCTAssertTrue(fileSystem.fileExists(atPath: "/Applications/Symaira.app.backup"))
        XCTAssertFalse(fileSystem.removed.contains { $0.lastPathComponent == "Symaira.app.backup" })
    }

    func testAStaleBackupThatCannotBeRemovedStopsBeforeTheInstalledAppIsTouched() async throws {
        struct StuckFileSystem: UpdateFileSystem {
            let inner: ScriptedFileSystem
            func fileExists(atPath path: String) -> Bool { path.hasSuffix(".backup") || inner.fileExists(atPath: path) }
            func isWritableFile(atPath path: String) -> Bool { true }
            func moveItem(at src: URL, to dst: URL) throws { try inner.moveItem(at: src, to: dst) }
            func removeItem(at url: URL) throws { throw CocoaError(.fileWriteNoPermission) }
            func bundleIdentity(of appURL: URL) -> UpdateBundleIdentity? { inner.bundleIdentity(of: appURL) }
        }
        let (zip, sums) = try goodZip()
        let inner = ScriptedFileSystem(installed: installedURL)
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: StuckFileSystem(inner: inner), runner: FixtureRunner())
        }
        XCTAssertEqual(error, .swapFailed)
        XCTAssertTrue(inner.moves.isEmpty)
    }

    func testAnInstalledAppThatFailsTheCheckAfterTheSwapIsRolledBackAndNotLaunched() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        // What sits at the install location after the swap is not what was verified.
        fileSystem.installedIdentity = UpdateBundleIdentity(identifier: "com.symaira.desktop", version: "0.1.0")
        let relauncher = RecordingRelauncher()
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem,
                          runner: FixtureRunner(), relauncher: relauncher)
        }
        XCTAssertEqual(error, .installedAppInvalid(restored: true, backupPath: "/Applications/Symaira.app.backup"))
        XCTAssertNil(relauncher.relaunched)
        XCTAssertFalse(fileSystem.removed.contains { $0.lastPathComponent == "Symaira.app.backup" })
        XCTAssertEqual(fileSystem.moves.last?.dst, installedURL, "the backup went back")
        XCTAssertEqual(fileSystem.moves.last?.src.lastPathComponent, "Symaira.app.backup")
    }

    func testAnInstalledAppThatFailsTheCheckAndCannotBeRolledBackIsReportedWithTheBackupLocation() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        fileSystem.installedIdentity = nil
        fileSystem.failingMoves = [3, 4]  // the quarantine move and the restore both fail
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem, runner: FixtureRunner())
        }
        guard case .installedAppInvalid(let restored, let path) = error else { return XCTFail("got \(String(describing: error))") }
        XCTAssertFalse(restored)
        XCTAssertEqual(path, "/Applications/Symaira.app.backup")
        XCTAssertTrue(fileSystem.fileExists(atPath: "/Applications/Symaira.app.backup"))
    }

    func testALaunchFailureKeepsTheBackupRollsBackAndReports() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        let relauncher = RecordingRelauncher()
        relauncher.fail = true
        relauncher.log = fileSystem.log
        let collector = StageCollector()
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem,
                          runner: FixtureRunner(), relauncher: relauncher, progress: { collector.record($0) })
        }
        XCTAssertEqual(error, .relaunchFailed(restored: true, backupPath: "/Applications/Symaira.app.backup"))
        XCTAssertFalse(fileSystem.removed.contains { $0.lastPathComponent == "Symaira.app.backup" }, "the backup was never deleted")
        XCTAssertEqual(fileSystem.moves.last?.src.lastPathComponent, "Symaira.app.backup")
        XCTAssertEqual(fileSystem.moves.last?.dst, installedURL)
        XCTAssertFalse(collector.stages.contains(.succeeded))
    }

    func testALaunchFailureWithAFailedRollbackNamesTheBackup() async throws {
        let (zip, sums) = try goodZip()
        let fileSystem = ScriptedFileSystem(installed: installedURL)
        fileSystem.failingMoves = [3, 4]
        let relauncher = RecordingRelauncher()
        relauncher.fail = true
        let error = await installError {
            try await run(zip: zip, checksums: sums, installedAppURL: installedURL, fileSystem: fileSystem,
                          runner: FixtureRunner(), relauncher: relauncher)
        }
        XCTAssertEqual(error, .relaunchFailed(restored: false, backupPath: "/Applications/Symaira.app.backup"))
        XCTAssertTrue(fileSystem.fileExists(atPath: "/Applications/Symaira.app.backup"))
    }

    // MARK: - Staging

    func testTheStagingFolderIsPrivateAndAlwaysRemoved() async throws {
        let parent = try folder("tmp")
        let staging = try UpdateInstaller.makeStagingDirectory(under: parent)
        let mode = try FileManager.default.attributesOfItem(atPath: staging.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode.map { $0 & 0o777 }, 0o700)
        XCTAssertEqual(staging.deletingLastPathComponent().path, parent.path)

        let (zip, sums) = try goodZip()
        for failing in [false, true] {
            let runner = FixtureRunner()
            runner.verifyStatus = failing ? 1 : 0
            let stagingRoot = try folder(failing ? "stagingA" : "stagingB")
            _ = try? await run(zip: zip, checksums: sums, installedAppURL: installedURL,
                               fileSystem: ScriptedFileSystem(installed: installedURL), runner: runner, staging: stagingRoot)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path), [], "failing=\(failing)")
        }
    }

    // MARK: - Real files: a release-shaped ZIP into a temporary Applications folder

    /// `ditto -c -k --sequesterRsrc --keepParent`, like `release.yml`, with a framework link inside.
    func testAReleaseShapedDittoZipReplacesTheInstalledAppWithRealMoves() async throws {
        let (applications, installed) = try installedApp()
        let source = try folder("source")
        let fresh = source.appendingPathComponent("SymDesk.app", isDirectory: true)
        let framework = fresh.appendingPathComponent("Contents/Frameworks/X.framework/Versions")
        try FileManager.default.createDirectory(at: framework.appendingPathComponent("A"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Current").path, withDestinationPath: "A")
        try TestZip.infoPlist(identifier: "com.symaira", version: version)
            .write(to: fresh.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        try "new".write(to: fresh.appendingPathComponent("Contents/marker"), atomically: true, encoding: .utf8)
        let zip = root.appendingPathComponent("release.zip")
        let made = try DefaultUpdateProcessRunner().run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", fresh.path, zip.path])
        XCTAssertEqual(made.status, 0, made.output)

        let relauncher = RecordingRelauncher()
        try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installed,
                      runner: FixtureRunner(), relauncher: relauncher)

        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker"), encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: applications.path), ["Symaira.app"], "no backup is left")
        XCTAssertEqual(relauncher.relaunched, installed)
    }

    func testARealLaunchFailureRestoresTheOldAppOnDiskAndKeepsItsFiles() async throws {
        let (applications, installed) = try installedApp(marker: "old")
        let zip = try writeZip(TestZip.app() + [.file("SymDesk.app/Contents/marker", "new")])
        let relauncher = RecordingRelauncher()
        relauncher.fail = true
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installed,
                          runner: FixtureRunner(), relauncher: relauncher)
        }
        XCTAssertEqual(error, .relaunchFailed(restored: true, backupPath: applications.appendingPathComponent("Symaira.app.backup").path))
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker"), encoding: .utf8), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: applications.path), ["Symaira.app"])
    }

    func testARealInstallOfAWrongVersionLeavesTheInstalledAppUntouched() async throws {
        let (applications, installed) = try installedApp(marker: "old")
        let zip = try writeZip(TestZip.app(version: "0.13.9") + [.file("SymDesk.app/Contents/marker", "new")])
        let error = await installError {
            try await run(zip: zip, checksums: try checksumLine(for: zip), installedAppURL: installed, runner: FixtureRunner())
        }
        XCTAssertEqual(error, .bundleIdentityMismatch)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker"), encoding: .utf8), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: applications.path), ["Symaira.app"])
    }

    // MARK: - Parsing

    func testParseTeamIdentifierHandlesNotSet() {
        XCTAssertNil(UpdateInstaller.parseTeamIdentifier(from: "TeamIdentifier=not set"))
        XCTAssertEqual(UpdateInstaller.parseTeamIdentifier(from: "Executable=/x\nTeamIdentifier=ABCDE12345\n"), "ABCDE12345")
        XCTAssertNil(UpdateInstaller.parseTeamIdentifier(from: "no such line"))
    }

    func testTheZipReaderListsARealDittoArchive() throws {
        let source = try folder("src")
        let app = source.appendingPathComponent("SymDesk.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try "x".write(to: app.appendingPathComponent("a"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent("link").path, withDestinationPath: "a")
        let zip = root.appendingPathComponent("real.zip")
        XCTAssertEqual(try DefaultUpdateProcessRunner().run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", source.appendingPathComponent("SymDesk.app").path, zip.path]).status, 0)
        let entries = try ZipListing.entries(of: zip)
        XCTAssertTrue(entries.contains { $0.name == "SymDesk.app/Contents/a" && !$0.isSymlink })
        XCTAssertTrue(entries.contains { $0.name == "SymDesk.app/Contents/link" && $0.isSymlink })
        XCTAssertNoThrow(try ZipListing.validate(entries))
    }
}
