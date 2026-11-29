import SymDeskCore
import SymairaUpdateCheck
import XCTest

@testable import SymDesk

/// The install decision of the Settings ▸ General ▸ Updates block (module
/// plan A2.5): which asset, which installation may be replaced, which
/// publisher. Everything runs on fixtures: no network, no `/Applications`,
/// no Homebrew, no real signing identity, no real defaults.
final class DeskUpdatePolicyTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "desk-update-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    static let zipURL = "https://github.com/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip"
    static let dmgURL =
        "https://github.com/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0-macos.dmg"

    /// The assets `release.yml` uploads for the app, next to the CLI archives.
    static func release(tag: String = "v0.14.0", assets: [Asset]? = nil) -> ReleaseInfo {
        ReleaseInfo(
            tagName: tag, htmlURL: "https://github.com/danieljustus/symaira/releases/tag/\(tag)",
            assets: assets ?? [
                Asset(name: "symdesk_0.14.0_darwin_arm64.tar.gz", browserDownloadURL: "https://github.com/danieljustus/symaira/releases/download/v0.14.0/symdesk_0.14.0_darwin_arm64.tar.gz", size: 10),
                Asset(name: "Symaira-0.14.0.zip", browserDownloadURL: zipURL, size: 20),
                Asset(name: "Symaira-0.14.0-macos.dmg", browserDownloadURL: dmgURL, size: 30),
            ])
    }

    static func environment(
        method: InstallMethod = .directDownload, cask: Bool = false, team: String? = "ABCDE12345",
        path: String = "/Applications/Symaira.app"
    ) -> DeskUpdatePolicy.Environment {
        DeskUpdatePolicy.Environment(
            appURL: URL(fileURLWithPath: path), installMethod: { _ in method }, isCaskManaged: { cask },
            teamIdentifier: { team })
    }

    // MARK: - Tag and asset

    func testOnlyAPlainStableTagYieldsAVersionAndAnArchiveName() {
        XCTAssertEqual(DeskUpdatePolicy.version(fromTag: "v0.14.0"), "0.14.0")
        XCTAssertEqual(DeskUpdatePolicy.version(fromTag: "0.14.0"), "0.14.0")
        XCTAssertEqual(DeskUpdatePolicy.archiveName(forTag: "v1.2.3"), "Symaira-1.2.3.zip")
        for bad in ["", "v", "v1.2", "v1.2.3.4", "v1.2.3-rc1", "v1.2.x", "main", "v1.2.3/../x", "../v1.2.3", "v1..3", "v١.٢.٣"] {
            XCTAssertNil(DeskUpdatePolicy.version(fromTag: bad), bad)
            XCTAssertNil(DeskUpdatePolicy.archiveName(forTag: bad), bad)
        }
    }

    func testTheArchiveIsTheZipAndNotTheDiskImageOrACLIArchive() {
        XCTAssertEqual(DeskUpdatePolicy.installAsset(in: Self.release()), .archive(URL(string: Self.zipURL)!))
    }

    /// The pre-rename ZIP name belonged to a `com.symaira.desktop` build,
    /// which the installer rejects on identity anyway. It is not accepted.
    func testThePreviousArchiveNameIsRejected() {
        let legacyURL = Self.zipURL.replacingOccurrences(of: "Symaira-0.14.0.zip", with: "SymDesk-0.14.0.zip")
        let legacy = Self.release(assets: [
            Asset(name: "SymDesk-0.14.0.zip", browserDownloadURL: legacyURL, size: 20)
        ])
        XCTAssertEqual(DeskUpdatePolicy.installAsset(in: legacy), .missing)
        XCTAssertEqual(DeskUpdatePolicy.archiveNames(forTag: "v0.14.0"),
                       ["Symaira-0.14.0.zip"])
    }

    func testAReleaseWithOnlyTheDiskImageHasNoInstallableAsset() {
        let dmgOnly = Self.release(assets: [
            Asset(name: "Symaira-0.14.0-macos.dmg", browserDownloadURL: Self.dmgURL, size: 30)
        ])
        XCTAssertEqual(DeskUpdatePolicy.installAsset(in: dmgOnly), .missing)
        XCTAssertEqual(DeskUpdatePolicy.block(for: dmgOnly, in: Self.environment()), .noArchive)
        XCTAssertTrue(DeskUpdatePolicy.Block.noArchive.note.contains("disk image"))
    }

    func testAnArchiveForAnotherVersionIsNotTheAsset() {
        let stale = Self.release(assets: [
            Asset(name: "SymDesk-0.13.3.zip", browserDownloadURL: Self.zipURL.replacingOccurrences(of: "0.14.0.zip", with: "0.13.3.zip"), size: 20)
        ])
        XCTAssertEqual(DeskUpdatePolicy.installAsset(in: stale), .missing)
    }

    func testOnlyThisRepositoriesReleaseDownloadsOverHTTPSAreTrusted() {
        let tag = "v0.14.0"
        let good = URL(string: Self.zipURL)!
        XCTAssertTrue(DeskUpdatePolicy.isTrustedDownload(good, tag: tag))
        let bad = [
            "http://github.com/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://example.com/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://github.com.evil.example/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://github.com/someone/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://github.com/danieljustus/symaira-brain/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://github.com/danieljustus/symaira/releases/download/v0.13.0/Symaira-0.14.0.zip",
            // GitHub redirects humans from the old repository name, but the
            // updater pins the canonical path of the renamed repository.
            "https://github.com/danieljustus/symaira-desktop/releases/download/v0.14.0/Symaira-0.14.0.zip",
            "https://github.com/danieljustus/symaira/releases/download/v0.14.0/Symaira-0.14.0.zip?token=x",
            "https://github.com/danieljustus/symaira/archive/refs/tags/v0.14.0.zip",
            "file:///tmp/Symaira-0.14.0.zip",
        ]
        for text in bad {
            XCTAssertFalse(DeskUpdatePolicy.isTrustedDownload(URL(string: text)!, tag: tag), text)
        }
        let redirected = Self.release(assets: [
            Asset(name: "Symaira-0.14.0.zip", browserDownloadURL: "https://example.com/Symaira-0.14.0.zip", size: 20)
        ])
        XCTAssertEqual(DeskUpdatePolicy.installAsset(in: redirected), .untrusted)
        XCTAssertEqual(DeskUpdatePolicy.block(for: redirected, in: Self.environment()), .untrustedArchive)
    }

    // MARK: - Who may install

    func testAHomebrewManagedAppIsNeverReplacedFromInside() {
        let release = Self.release()
        // By path (a copy under the Homebrew prefix) ...
        XCTAssertEqual(
            DeskUpdatePolicy.block(for: release, in: Self.environment(method: .homebrew)), .homebrew)
        // ... and by receipt: a cask puts a plain copy into /Applications, whose path says nothing.
        XCTAssertEqual(DeskUpdatePolicy.block(for: release, in: Self.environment(cask: true)), .homebrew)
        let note = DeskUpdatePolicy.Block.homebrew.note
        XCTAssertTrue(note.contains("brew upgrade --cask symaira-app`"), note)
        XCTAssertTrue(note.contains("Homebrew"))
    }

    func testHomebrewWinsOverTheOtherReasons() {
        let environment = Self.environment(method: .homebrew, cask: true, team: nil)
        XCTAssertEqual(DeskUpdatePolicy.block(for: Self.release(assets: []), in: environment), .homebrew)
    }

    func testAnUnsignedRunningAppCannotInstallBecauseThereIsNoPublisherToCompare() {
        XCTAssertEqual(DeskUpdatePolicy.block(for: Self.release(), in: Self.environment(team: nil)), .unsigned)
    }

    func testATranslocatedAppAndOtherInstallMethodsAreRefused() {
        let translocated = Self.environment(path: "/private/var/folders/xy/AppTranslocation/ABC/d/SymDesk.app")
        XCTAssertEqual(DeskUpdatePolicy.block(for: Self.release(), in: translocated), .translocated)
        for method in [InstallMethod.buildFromSource, .goInstall, .packageManager] {
            XCTAssertEqual(
                DeskUpdatePolicy.block(for: Self.release(), in: Self.environment(method: method)),
                .unsupportedInstall(method), method.rawValue)
        }
    }

    func testADirectDownloadWithASignatureAndAnArchiveMayInstall() {
        XCTAssertNil(DeskUpdatePolicy.block(for: Self.release(), in: Self.environment()))
        XCTAssertNil(DeskUpdatePolicy.block(for: Self.release(), in: Self.environment(method: .unknown)))
    }

    func testEveryBlockExplainsItselfWithAReasonAndANextStep() {
        let blocks: [DeskUpdatePolicy.Block] = [
            .homebrew, .translocated, .unsupportedInstall(.buildFromSource), .unsigned, .noArchive, .untrustedArchive,
        ]
        for block in blocks {
            XCTAssertGreaterThan(block.note.count, 40, "\(block)")
            XCTAssertTrue(block.note.hasSuffix("."), "\(block)")
        }
    }

    // MARK: - Homebrew receipts

    func testACaskReceiptFolderWithContentMeansHomebrewOwnsTheApp() throws {
        let root = try makeFolder()
        let caskroom = root.appending(path: "Caskroom").path
        XCTAssertFalse(HomebrewCask.isInstalled(token: "symaira", roots: [caskroom]), "no Caskroom at all")

        let folder = URL(fileURLWithPath: caskroom).appending(path: "symaira")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(HomebrewCask.isInstalled(token: "symaira", roots: [caskroom]), "an empty leftover folder")

        try FileManager.default.createDirectory(
            at: folder.appending(path: "0.13.3/.metadata"), withIntermediateDirectories: true)
        XCTAssertTrue(HomebrewCask.isInstalled(token: "symaira", roots: [caskroom]))
        XCTAssertFalse(HomebrewCask.isInstalled(token: "symbrain", roots: [caskroom]), "another cask")
        XCTAssertTrue(HomebrewCask.isInstalled(token: "symaira", roots: ["/nonexistent", caskroom]))
    }

    func testTheCaskroomRootsCoverTheStandardPrefixesTheUsersPrefixesAndHomebrewPrefix() {
        let roots = HomebrewCask.roots(environment: [:], home: "/Users/someone")
        XCTAssertEqual(
            roots,
            [
                "/opt/homebrew/Caskroom", "/usr/local/Caskroom", "/Users/someone/homebrew/Caskroom",
                "/Users/someone/.homebrew/Caskroom", "/Users/someone/Homebrew/Caskroom",
            ])
        XCTAssertEqual(
            HomebrewCask.roots(environment: ["HOMEBREW_PREFIX": "/custom/brew"], home: "/Users/someone").first,
            "/custom/brew/Caskroom")
        XCTAssertFalse(
            HomebrewCask.roots(environment: ["HOMEBREW_PREFIX": ""], home: "/Users/someone").contains("/Caskroom"))
    }

    /// A cask in a user prefix (`~/homebrew`) is found without `HOMEBREW_PREFIX`, which a
    /// Finder-launched app does not inherit.
    func testACaskInAUserPrefixIsFoundWithoutHomebrewPrefixInTheEnvironment() throws {
        let home = try makeFolder()
        let receipt = home.appending(path: "homebrew/Caskroom/symaira/0.13.3/.metadata")
        try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: true)
        let roots = HomebrewCask.roots(environment: [:], home: home.path)
        XCTAssertTrue(HomebrewCask.isInstalled(token: "symaira", roots: roots))
    }

    func testAnAppInsideACaskroomIsHomebrewsEvenWithNoReceiptAndAnUnknownInstallMethod() {
        let environment = Self.environment(
            method: .unknown, cask: false, path: "/custom/prefix/Caskroom/symaira/0.13.3/SymDesk.app")
        XCTAssertEqual(DeskUpdatePolicy.block(for: Self.release(), in: environment), .homebrew)
        XCTAssertTrue(HomebrewCask.isInsideCaskroom(URL(fileURLWithPath: "/x/Caskroom/y/SymDesk.app")))
        XCTAssertFalse(HomebrewCask.isInsideCaskroom(URL(fileURLWithPath: "/Applications/Symaira.app")))
    }

    /// Residual, documented in `HomebrewCask`: a cask under a custom prefix that nothing here can
    /// see (no receipt in a known root, no `HOMEBREW_PREFIX`, an ordinary /Applications copy) is
    /// not detected. This test pins that behavior so a change of the contract is deliberate.
    func testAnUndetectableCustomPrefixCaskIsTheDocumentedResidual() {
        XCTAssertNil(DeskUpdatePolicy.block(for: Self.release(), in: Self.environment()))
    }

    // MARK: - Code signature

    func testTeamIdentifierShapeIsTenUppercaseLettersOrDigits() {
        for good in ["ABCDE12345", "M4744F3TAA", "0123456789"] {
            XCTAssertTrue(UpdateInstaller.isTeamIdentifier(good), good)
        }
        for bad in ["", "abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE-2345", "ABCDE 2345", "ÄBCDE12345", "ABCDE\"345"] {
            XCTAssertFalse(UpdateInstaller.isTeamIdentifier(bad), bad)
        }
    }

    func testAnAdHocSignedOrMissingBundleHasNoTeamIdentifier() throws {
        let folder = try makeFolder()
        let copy = folder.appending(path: "true")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: copy)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", copy.path]
        sign.standardError = Pipe()
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0, "the fixture must be ad-hoc signed")
        XCTAssertNil(CodeSignature.teamIdentifier(of: copy))
        XCTAssertNil(CodeSignature.teamIdentifier(of: folder.appending(path: "missing.app")))
    }

    /// Cross-check against `codesign` on whatever team-signed app this Mac has.
    /// Skipped (not passed) on a Mac with none.
    func testTheSecurityFrameworkAgreesWithCodesignOnATeamSignedApp() throws {
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        for name in apps where name.hasSuffix(".app") {
            let url = URL(fileURLWithPath: "/Applications/\(name)")
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            tool.arguments = ["-dvv", url.path]
            let pipe = Pipe()
            tool.standardError = pipe
            tool.standardOutput = pipe
            guard (try? tool.run()) != nil else { continue }
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            tool.waitUntilExit()
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("TeamIdentifier=") }),
                !line.hasSuffix("not set")
            else { continue }
            XCTAssertEqual(CodeSignature.teamIdentifier(of: url), String(line.dropFirst("TeamIdentifier=".count)), name)
            return
        }
        throw XCTSkip("no team-signed app in /Applications to compare against")
    }
}
