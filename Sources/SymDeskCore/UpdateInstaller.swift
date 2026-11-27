import CryptoKit
import Darwin
import Foundation

public enum UpdateInstallError: Error, Sendable, Equatable {
    case appTranslocated
    case installLocationNotWritable
    case downloadFailed
    /// `checksums.txt` of the release could not be fetched or has no exact, unambiguous line for the archive.
    case checksumUnavailable
    /// The downloaded bytes are not the archive `checksums.txt` lists.
    case checksumMismatch
    case extractionFailed
    /// The archive holds a path outside the app, a link out of the app, a special file or anything besides the app.
    case unsafeArchive
    case noAppBundleInArchive
    case multipleAppsInArchive
    /// The app's bundle identifier or version is not the one the release names.
    case bundleIdentityMismatch
    case signatureVerificationFailed
    case teamIdentifierMismatch
    /// `spctl --assess --type execute` (Gatekeeper, notarization) refused the app.
    case gatekeeperRejected
    /// The new app could not be put in place; the previous app is in its place.
    case swapFailed
    /// The new app could not be put in place and the previous app could not be put back.
    /// It is at `backupPath`.
    case rollbackFailed(backupPath: String)
    /// The app at the install location failed verification after the swap. `restored` says whether the
    /// previous app is back; when it is not, it is at `backupPath`.
    case installedAppInvalid(restored: Bool, backupPath: String)
    /// The new app did not start. `restored` and `backupPath` as for `installedAppInvalid`.
    case relaunchFailed(restored: Bool, backupPath: String)
}

public enum InstallStage: Equatable, Sendable {
    case idle
    case downloading
    case verifying
    case swapping
    case relaunching
    case succeeded
    case failed(UpdateInstallError)
}

/// The identity an app bundle declares in its `Info.plist`.
public struct UpdateBundleIdentity: Equatable, Sendable {
    public var identifier: String?
    public var version: String?

    public init(identifier: String?, version: String?) {
        self.identifier = identifier
        self.version = version
    }
}

/// Filesystem operations the installer needs, injectable so tests never touch the real disk
/// for the move/rollback logic (the archive is still extracted to a real temp directory).
public protocol UpdateFileSystem: Sendable {
    func fileExists(atPath path: String) -> Bool
    func isWritableFile(atPath path: String) -> Bool
    func moveItem(at src: URL, to dst: URL) throws
    func removeItem(at url: URL) throws
    /// `CFBundleIdentifier` and `CFBundleShortVersionString` of the app at `appURL`, or nil if unreadable.
    func bundleIdentity(of appURL: URL) -> UpdateBundleIdentity?
}

extension UpdateFileSystem {
    public func bundleIdentity(of appURL: URL) -> UpdateBundleIdentity? {
        let plist = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
            let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
            let values = object as? [String: Any]
        else { return nil }
        return UpdateBundleIdentity(
            identifier: values["CFBundleIdentifier"] as? String,
            version: values["CFBundleShortVersionString"] as? String)
    }
}

public struct DefaultUpdateFileSystem: UpdateFileSystem {
    public init() {}

    public func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func isWritableFile(atPath path: String) -> Bool {
        FileManager.default.isWritableFile(atPath: path)
    }

    public func moveItem(at src: URL, to dst: URL) throws {
        try FileManager.default.moveItem(at: src, to: dst)
    }

    public func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
}

/// Runs a subprocess and captures its combined stdout+stderr, injectable so tests can simulate
/// `ditto`/`codesign`/`spctl` outcomes without invoking the real tools.
public protocol UpdateProcessRunner: Sendable {
    func run(_ launchPath: String, _ arguments: [String]) throws -> (status: Int32, output: String)
}

public struct DefaultUpdateProcessRunner: UpdateProcessRunner {
    public init() {}

    public func run(_ launchPath: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }
}

/// Downloads a release asset to a local temporary file, injectable so tests never hit the network.
/// The returned file belongs to the installer, which copies it into its private staging folder
/// and deletes it.
public protocol UpdateAssetDownloader: Sendable {
    func download(from url: URL) async throws -> URL
}

public struct URLSessionAssetDownloader: UpdateAssetDownloader {
    public init() {}

    public func download(from url: URL) async throws -> URL {
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateInstallError.downloadFailed
        }
        return tempURL
    }
}

/// Starts the new app after a successful swap. It returns only when the new app is running and
/// throws when it is not, so the installer can keep the backup and roll back. It never exits the
/// process: the caller shuts the old app down normally once the install reports success.
public protocol AppRelauncher: Sendable {
    func relaunch(appURL: URL) async throws
}

/// Headless relaunch through `/usr/bin/open`; the GUI uses `NSWorkspace` instead
/// (`WorkspaceAppRelauncher`), which reports the started process.
public struct ProcessAppRelauncher: AppRelauncher {
    public struct NotStarted: Error, Equatable {}

    public init() {}

    public func relaunch(appURL: URL) async throws {
        let result = try DefaultUpdateProcessRunner().run("/usr/bin/open", ["-n", appURL.path])
        guard result.status == 0 else { throw NotStarted() }
    }
}

/// The central directory of a ZIP archive, read without extracting anything, so names and link
/// entries can be judged before `ditto` writes a byte.
struct ZipListing {
    struct Entry: Equatable {
        let name: String
        let isSymlink: Bool
    }

    /// Anything this reader cannot judge is refused (ZIP64, encryption, a damaged directory).
    static func entries(of url: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size >= 22 else { throw UpdateInstallError.extractionFailed }
        let tailLength = min(size, 65_557)
        try handle.seek(toOffset: size - tailLength)
        let tail = [UInt8](try handle.read(upToCount: Int(tailLength)) ?? Data())
        guard let eocd = (0...(tail.count - 22)).reversed().first(where: { u32(tail, $0) == 0x0605_4b50 }) else {
            throw UpdateInstallError.extractionFailed
        }
        let total = Int(u16(tail, eocd + 10))
        let directorySize = UInt64(u32(tail, eocd + 12))
        let directoryOffset = UInt64(u32(tail, eocd + 16))
        guard total != 0xFFFF, directorySize != 0xFFFF_FFFF, directoryOffset != 0xFFFF_FFFF,
            directoryOffset + directorySize <= size, directorySize <= 64 << 20
        else { throw UpdateInstallError.extractionFailed }
        try handle.seek(toOffset: directoryOffset)
        let directory = [UInt8](try handle.read(upToCount: Int(directorySize)) ?? Data())
        guard directory.count == Int(directorySize) else { throw UpdateInstallError.extractionFailed }

        var entries: [Entry] = []
        var cursor = 0
        for _ in 0..<total {
            guard cursor + 46 <= directory.count, u32(directory, cursor) == 0x0201_4b50 else {
                throw UpdateInstallError.extractionFailed
            }
            let madeBy = u16(directory, cursor + 4)
            let flags = u16(directory, cursor + 8)
            let nameLength = Int(u16(directory, cursor + 28))
            let extraLength = Int(u16(directory, cursor + 30))
            let commentLength = Int(u16(directory, cursor + 32))
            let external = u32(directory, cursor + 38)
            guard flags & 0x1 == 0, cursor + 46 + nameLength + extraLength + commentLength <= directory.count else {
                throw UpdateInstallError.extractionFailed
            }
            let nameBytes = directory[(cursor + 46)..<(cursor + 46 + nameLength)]
            guard let name = String(bytes: nameBytes, encoding: .utf8) else { throw UpdateInstallError.unsafeArchive }
            let unixHost = (madeBy >> 8) == 3
            let mode = unixHost ? (external >> 16) & 0o170000 : 0
            entries.append(Entry(name: name, isSymlink: mode == 0o120000))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    private static func u16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    /// Judges the names: no absolute path, no `..`, no backslash or NUL, no top-level link, and
    /// exactly one top-level `.app` (case-insensitively) besides macOS's `__MACOSX` resource folder.
    static func validate(_ entries: [Entry]) throws {
        var tops: Set<String> = []
        var others = false
        for entry in entries {
            let name = entry.name
            guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0") else {
                throw UpdateInstallError.unsafeArchive
            }
            let parts = name.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard let first = parts.first, !parts.contains(".."), !parts.contains(".") else {
                throw UpdateInstallError.unsafeArchive
            }
            if first == "__MACOSX" { continue }
            if first.lowercased().hasSuffix(".app") {
                if parts.count == 1, entry.isSymlink { throw UpdateInstallError.unsafeArchive }
                tops.insert(first)
            } else {
                others = true
            }
        }
        if tops.isEmpty { throw UpdateInstallError.noAppBundleInArchive }
        // Two names that differ only in case are two apps here and one folder on a case-insensitive volume.
        if tops.count > 1 { throw UpdateInstallError.multipleAppsInArchive }
        if others { throw UpdateInstallError.unsafeArchive }
    }
}

/// Downloads, verifies and swaps in a newer build of the app, with rollback on failure.
///
/// The chain, in order, and every step refuses with nothing changed until the swap:
/// 1. the archive and the release's `checksums.txt` are fetched; the archive is copied into a
///    private (0700) staging folder and its SHA-256 must equal the one exact line
///    `<sha256>  Symaira-<version>.zip` of `checksums.txt`;
/// 2. the ZIP's central directory is judged before extraction (names, one app, no top-level link);
/// 3. `ditto` extracts into the staging folder; the tree must hold exactly one app and no link that
///    leaves it, no special file;
/// 4. the app's bundle identifier and version are the ones the release names, its code signature is
///    valid, carries the running app's Team ID anchored in Apple's root, and `spctl` accepts it;
/// 5. the installed app is moved to a backup, the staged app moved in, and the installed copy is
///    verified again (steps 4's checks on the destination) before anything is discarded;
/// 6. the new app is started and confirmed running, and only then is the backup deleted.
/// A failed step after the first move rolls back; a failed rollback is reported with the backup path.
///
/// `performInstall` is a `nonisolated static` function so a future headless `symdesk update` path
/// can call it without deadlocking on the main thread; `UpdateInstaller` is the `@MainActor`
/// `ObservableObject` wrapper that surfaces `stage` to SwiftUI.
@MainActor
public final class UpdateInstaller: ObservableObject {
    public static let shared = UpdateInstaller()

    /// The bundle identifier of the app (`project.yml`, `PRODUCT_BUNDLE_IDENTIFIER`).
    nonisolated public static let appBundleIdentifier = "com.symaira"
    /// One release of compatibility: a ZIP published under the old name still
    /// installs when its checksum line and bundle ID match.
    nonisolated public static let legacyAssetPrefix = "SymDesk-"

    @Published public private(set) var stage: InstallStage = .idle

    private init() {}

    public func install(
        downloadURL: URL,
        installedAppURL: URL,
        expectedVersion: String,
        expectedTeamIdentifier: String,
        fileSystem: any UpdateFileSystem = DefaultUpdateFileSystem(),
        processRunner: any UpdateProcessRunner = DefaultUpdateProcessRunner(),
        downloader: any UpdateAssetDownloader = URLSessionAssetDownloader(),
        relauncher: any AppRelauncher = ProcessAppRelauncher()
    ) async {
        do {
            try await Self.performInstall(
                downloadURL: downloadURL,
                installedAppURL: installedAppURL,
                expectedVersion: expectedVersion,
                expectedTeamIdentifier: expectedTeamIdentifier,
                fileSystem: fileSystem,
                processRunner: processRunner,
                downloader: downloader,
                relauncher: relauncher,
                progress: { [weak self] newStage in
                    Task { @MainActor in self?.stage = newStage }
                }
            )
        } catch let error as UpdateInstallError {
            stage = .failed(error)
        } catch {
            stage = .failed(.downloadFailed)
        }
    }

    /// The team identifier of the currently running app, or `nil` if unsigned.
    nonisolated public static func currentTeamIdentifier(
        appURL: URL = Bundle.main.bundleURL,
        processRunner: any UpdateProcessRunner = DefaultUpdateProcessRunner()
    ) -> String? {
        guard let result = try? processRunner.run("/usr/bin/codesign", ["-dvv", appURL.path]) else {
            return nil
        }
        return parseTeamIdentifier(from: result.output)
    }

    nonisolated static func parseTeamIdentifier(from codesignOutput: String) -> String? {
        for line in codesignOutput.split(separator: "\n") {
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let value = line.dropFirst("TeamIdentifier=".count)
            return value == "not set" ? nil : String(value)
        }
        return nil
    }

    /// Ten upper-case letters or digits, nothing else.
    nonisolated public static func isTeamIdentifier(_ text: String) -> Bool {
        text.utf8.count == 10 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) }
    }

    nonisolated static func isTranslocated(appPath: String) -> Bool {
        appPath.contains("/AppTranslocation/")
    }

    // MARK: - Checksum

    /// The digest of the one exact line `<64 lowercase hex>␣␣<assetName>`; nil when there is no such
    /// line or more than one line names the asset (an ambiguous manifest is no manifest).
    nonisolated static func expectedDigest(inChecksums text: String, assetName: String) -> String? {
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let characters = Array(line)
            guard characters.count > 66, characters[64] == " ", characters[65] == " " else { continue }
            guard String(characters[66...]) == assetName else { continue }
            let digest = String(characters[0..<64])
            guard digest.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
                return nil
            }
            found.append(digest)
        }
        return found.count == 1 ? found[0] : nil
    }

    nonisolated public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Staging

    /// A new empty folder under `root`, readable by this user only.
    nonisolated static func makeStagingDirectory(under root: URL) throws -> URL {
        let url = root.appendingPathComponent("symdesk-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    // MARK: - Tree inspection

    nonisolated private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The single app of an extracted tree, after checking that nothing else is there and that no
    /// entry leaves the app: every entry is a regular file, directory or a relative link that stays
    /// inside the bundle (lexically and after resolution).
    nonisolated static func inspectExtractedTree(extractDir: URL) throws -> URL {
        let fileManager = FileManager.default
        let top = try fileManager.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil, options: [])
        let apps = top.filter { $0.pathExtension.lowercased() == "app" }
        if apps.isEmpty { throw UpdateInstallError.noAppBundleInArchive }
        if apps.count > 1 { throw UpdateInstallError.multipleAppsInArchive }
        guard top.count == 1, let app = apps.first else { throw UpdateInstallError.unsafeArchive }
        guard (try? fileManager.attributesOfItem(atPath: app.path)[.type] as? FileAttributeType) == .typeDirectory
        else { throw UpdateInstallError.unsafeArchive }

        if firstUnsafeEntry(in: app) != nil { throw UpdateInstallError.unsafeArchive }
        return app
    }

    /// What is wrong with the first entry of the app that is not a regular file, a directory or a
    /// relative link that stays inside the app; nil when every entry is fine.
    nonisolated static func firstUnsafeEntry(in app: URL) -> String? {
        let fileManager = FileManager.default
        guard let realApp = realPath(app.path) else { return "the app cannot be resolved" }
        guard
            let walker = fileManager.enumerator(
                at: app, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in false })
        else { return "the app cannot be read" }
        for case let url as URL in walker {
            let type = (try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) ?? nil
            switch type {
            case .typeRegular, .typeDirectory:
                continue
            case .typeSymbolicLink:
                guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else {
                    return "\(url.path): unreadable link"
                }
                guard !destination.hasPrefix("/") else { return "\(url.path): absolute link to \(destination)" }
                // Lexical walk by depth below the app root (no path prefixes: /var and /private/var differ).
                var depth = walker.level - 1
                for part in destination.split(separator: "/", omittingEmptySubsequences: true) {
                    if part == "." { continue }
                    depth += part == ".." ? -1 : 1
                    if depth < 0 { return "\(url.path): link to \(destination) leaves the app" }
                }
                if let resolved = realPath(url.path), resolved != realApp, !resolved.hasPrefix(realApp + "/") {
                    return "\(url.path): link resolves to \(resolved), outside \(realApp)"
                }
            default:
                return "\(url.path): not a regular file, directory or link"
            }
        }
        return nil
    }

    // MARK: - App verification

    /// Everything that must hold for an app before it replaces, and after it has replaced, the
    /// installed one: identity, signature, publisher, Gatekeeper.
    nonisolated static func verifyApp(
        at app: URL,
        expectedVersion: String,
        expectedTeamIdentifier: String,
        expectedBundleIdentifier: String,
        fileSystem: any UpdateFileSystem,
        processRunner: any UpdateProcessRunner
    ) throws {
        guard let identity = fileSystem.bundleIdentity(of: app),
            identity.identifier == expectedBundleIdentifier, identity.version == expectedVersion
        else { throw UpdateInstallError.bundleIdentityMismatch }

        let verifyResult = try processRunner.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path])
        guard verifyResult.status == 0 else { throw UpdateInstallError.signatureVerificationFailed }

        let infoResult = try processRunner.run("/usr/bin/codesign", ["-dvv", app.path])
        guard parseTeamIdentifier(from: infoResult.output) == expectedTeamIdentifier else {
            throw UpdateInstallError.teamIdentifierMismatch
        }
        // `TeamIdentifier` is the certificate's OU text, which a self-made certificate can set to
        // anything. Also require a chain to Apple's root with that OU. The team text is
        // interpolated into the requirement, so `performInstall` accepts only a real Team ID shape.
        let requirementResult = try processRunner.run(
            "/usr/bin/codesign",
            [
                "--verify", "--strict", "--deep", "-R",
                "=anchor apple generic and certificate leaf[subject.OU] = \"\(expectedTeamIdentifier)\"",
                app.path,
            ]
        )
        guard requirementResult.status == 0 else { throw UpdateInstallError.teamIdentifierMismatch }

        let assessment = try processRunner.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
        guard assessment.status == 0 else { throw UpdateInstallError.gatekeeperRejected }
    }

    // MARK: - Install

    nonisolated public static func performInstall(
        downloadURL: URL,
        installedAppURL: URL,
        expectedVersion: String,
        expectedTeamIdentifier: String,
        expectedBundleIdentifier: String = UpdateInstaller.appBundleIdentifier,
        stagingRoot: URL = FileManager.default.temporaryDirectory,
        fileSystem: any UpdateFileSystem = DefaultUpdateFileSystem(),
        processRunner: any UpdateProcessRunner = DefaultUpdateProcessRunner(),
        downloader: any UpdateAssetDownloader = URLSessionAssetDownloader(),
        relauncher: any AppRelauncher = ProcessAppRelauncher(),
        progress: @Sendable (InstallStage) -> Void = { _ in }
    ) async throws {
        if isTranslocated(appPath: installedAppURL.path) {
            throw UpdateInstallError.appTranslocated
        }
        // Only a real Team ID shape is ever put into a code requirement.
        guard isTeamIdentifier(expectedTeamIdentifier) else { throw UpdateInstallError.teamIdentifierMismatch }
        let primaryAssetName = "Symaira-\(expectedVersion).zip"
        let legacyAssetName = Self.legacyAssetPrefix + expectedVersion + ".zip"
        let assetName = downloadURL.lastPathComponent
        guard [primaryAssetName, legacyAssetName].contains(assetName) else {
            throw UpdateInstallError.downloadFailed
        }

        let installDir = installedAppURL.deletingLastPathComponent()
        guard fileSystem.isWritableFile(atPath: installDir.path) else {
            throw UpdateInstallError.installLocationNotWritable
        }

        progress(.downloading)
        let downloadedZip: URL
        let downloadedChecksums: URL?
        do {
            downloadedZip = try await downloader.download(from: downloadURL)
        } catch {
            throw UpdateInstallError.downloadFailed
        }
        do {
            downloadedChecksums = try await downloader.download(
                from: downloadURL.deletingLastPathComponent().appendingPathComponent("checksums.txt"))
        } catch {
            downloadedChecksums = nil
        }

        let stagingDir = try makeStagingDirectory(under: stagingRoot)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        // The bytes that are hashed are the bytes that are extracted: a private copy.
        let archiveURL = stagingDir.appendingPathComponent("archive.zip")
        do {
            try FileManager.default.copyItem(at: downloadedZip, to: archiveURL)
        } catch {
            throw UpdateInstallError.downloadFailed
        }
        try? FileManager.default.removeItem(at: downloadedZip)
        let checksumsText = downloadedChecksums.flatMap { url -> String? in
            defer { try? FileManager.default.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url), data.count <= 1 << 20 else { return nil }
            return String(data: data, encoding: .utf8)
        }

        progress(.verifying)
        guard let checksumsText,
            let expectedDigest = expectedDigest(inChecksums: checksumsText, assetName: assetName)
        else { throw UpdateInstallError.checksumUnavailable }
        guard let actualDigest = try? sha256Hex(of: archiveURL), actualDigest == expectedDigest else {
            throw UpdateInstallError.checksumMismatch
        }

        try ZipListing.validate(try ZipListing.entries(of: archiveURL))

        let extractDir = stagingDir.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(
            at: extractDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let extractResult = try processRunner.run("/usr/bin/ditto", ["-x", "-k", archiveURL.path, extractDir.path])
        guard extractResult.status == 0 else {
            throw UpdateInstallError.extractionFailed
        }
        // Nothing may have been written beside the extraction folder.
        let staged = ((try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []).sorted()
        guard staged == ["archive.zip", "extract"] else { throw UpdateInstallError.unsafeArchive }

        let stagedApp = try inspectExtractedTree(extractDir: extractDir)
        try verifyApp(
            at: stagedApp, expectedVersion: expectedVersion, expectedTeamIdentifier: expectedTeamIdentifier,
            expectedBundleIdentifier: expectedBundleIdentifier, fileSystem: fileSystem, processRunner: processRunner)

        progress(.swapping)
        let backupURL = installDir.appendingPathComponent(installedAppURL.lastPathComponent + ".backup")
        let rejectedURL = stagingDir.appendingPathComponent("rejected.app")

        /// Puts the previous app back. True only when it is at the install location afterwards.
        func restoreBackup() -> Bool {
            if fileSystem.fileExists(atPath: installedAppURL.path) {
                do {
                    try fileSystem.moveItem(at: installedAppURL, to: rejectedURL)
                } catch {
                    guard (try? fileSystem.removeItem(at: installedAppURL)) != nil else { return false }
                }
            }
            do {
                try fileSystem.moveItem(at: backupURL, to: installedAppURL)
            } catch {
                return false
            }
            return fileSystem.fileExists(atPath: installedAppURL.path)
        }

        if fileSystem.fileExists(atPath: backupURL.path) {
            // A leftover from an earlier run; if it cannot go, nothing has been touched yet.
            do { try fileSystem.removeItem(at: backupURL) } catch { throw UpdateInstallError.swapFailed }
        }
        do { try fileSystem.moveItem(at: installedAppURL, to: backupURL) } catch { throw UpdateInstallError.swapFailed }
        do {
            try fileSystem.moveItem(at: stagedApp, to: installedAppURL)
        } catch {
            throw restoreBackup() ? UpdateInstallError.swapFailed : .rollbackFailed(backupPath: backupURL.path)
        }

        do {
            try verifyApp(
                at: installedAppURL, expectedVersion: expectedVersion,
                expectedTeamIdentifier: expectedTeamIdentifier, expectedBundleIdentifier: expectedBundleIdentifier,
                fileSystem: fileSystem, processRunner: processRunner)
        } catch {
            throw UpdateInstallError.installedAppInvalid(restored: restoreBackup(), backupPath: backupURL.path)
        }

        progress(.relaunching)
        do {
            try await relauncher.relaunch(appURL: installedAppURL)
        } catch {
            throw UpdateInstallError.relaunchFailed(restored: restoreBackup(), backupPath: backupURL.path)
        }
        // The new app is running. Only now is the previous app discarded; if that fails the backup
        // stays beside the app and the next install removes it.
        try? fileSystem.removeItem(at: backupURL)
        progress(.succeeded)
    }
}
