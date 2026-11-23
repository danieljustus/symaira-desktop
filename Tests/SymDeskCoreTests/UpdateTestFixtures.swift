import Foundation
import XCTest

@testable import SymDeskCore

// Fixtures for the installer tests: a ZIP writer (so hostile archives can be
// built byte by byte in a temporary folder), a downloader that serves local
// files, a process runner that really runs `ditto` and fakes only the
// signature tools, and a file system that records and can fail moves.

enum TestCRC32 {
    static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }
}

struct TestZipEntry {
    var name: String
    var data = Data()
    /// Unix mode in the external attributes: a file, a directory or a symlink.
    var mode: UInt32 = 0o100644

    static func directory(_ name: String) -> TestZipEntry { TestZipEntry(name: name + "/", mode: 0o040755) }
    static func file(_ name: String, _ text: String) -> TestZipEntry { TestZipEntry(name: name, data: Data(text.utf8)) }
    static func symlink(_ name: String, to target: String) -> TestZipEntry {
        TestZipEntry(name: name, data: Data(target.utf8), mode: 0o120777)
    }
}

enum TestZip {
    static func build(_ entries: [TestZipEntry]) -> Data {
        var archive = Data()
        var central = Data()
        func u16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
        func u32(_ value: UInt32) -> Data {
            Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
        }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = TestCRC32.checksum(entry.data)
            let offset = UInt32(archive.count)
            archive += u32(0x0403_4b50) + u16(20) + u16(0x800) + u16(0) + u16(0) + u16(0x21) + u32(crc)
            archive += u32(UInt32(entry.data.count)) + u32(UInt32(entry.data.count))
            archive += u16(UInt16(name.count)) + u16(0) + name + entry.data
            central += u32(0x0201_4b50) + u16(3 << 8 | 20) + u16(20) + u16(0x800) + u16(0) + u16(0) + u16(0x21) + u32(crc)
            central += u32(UInt32(entry.data.count)) + u32(UInt32(entry.data.count))
            central += u16(UInt16(name.count)) + u16(0) + u16(0) + u16(0) + u16(0) + u32(entry.mode << 16)
            central += u32(offset) + name
        }
        let directoryOffset = UInt32(archive.count)
        archive += central
        archive += u32(0x0605_4b50) + u16(0) + u16(0) + u16(UInt16(entries.count)) + u16(UInt16(entries.count))
        archive += u32(UInt32(central.count)) + u32(directoryOffset) + u16(0)
        return archive
    }

    static func infoPlist(identifier: String, version: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>\(identifier)</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        </dict></plist>
        """
    }

    /// The entries of one release-shaped app, named `SymDesk.app` unless told otherwise.
    static func app(
        _ name: String = "SymDesk.app", identifier: String = "com.symaira.desktop", version: String = "0.14.0"
    ) -> [TestZipEntry] {
        [
            .directory(name), .directory(name + "/Contents"),
            .file(name + "/Contents/Info.plist", infoPlist(identifier: identifier, version: version)),
        ]
    }
}

/// A throw-away folder per test, removed afterwards.
class InstallerTestCase: XCTestCase {
    private(set) var root: URL!
    let version = "0.14.0"
    let team = "ABCDE12345"
    var assetName: String { "SymDesk-\(version).zip" }
    var downloadURL: URL {
        URL(string: "https://github.com/danieljustus/symaira-desktop/releases/download/v\(version)/\(assetName)")!
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func writeZip(_ entries: [TestZipEntry], as name: String = "fixture.zip") throws -> URL {
        let url = root.appendingPathComponent(name)
        try TestZip.build(entries).write(to: url)
        return url
    }

    /// `<sha256>  <asset>` for the file, as `package.py checksums` writes it.
    func checksumLine(for zip: URL, name: String? = nil) throws -> String {
        "\(try UpdateInstaller.sha256Hex(of: zip))  \(name ?? assetName)\n"
    }

    /// A temporary "Applications" folder holding an installed app with a marker file.
    func installedApp(marker: String = "old") throws -> (applications: URL, app: URL) {
        let applications = try folder("Applications")
        let app = applications.appendingPathComponent("SymDesk.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try marker.write(to: app.appendingPathComponent("Contents/marker"), atomically: true, encoding: .utf8)
        try TestZip.infoPlist(identifier: "com.symaira.desktop", version: "0.13.3")
            .write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        return (applications, app)
    }

    func run(
        zip: URL, checksums: String?, installedAppURL: URL,
        fileSystem: any UpdateFileSystem = DefaultUpdateFileSystem(), runner: UpdateProcessRunner,
        relauncher: AppRelauncher = RecordingRelauncher(), staging: URL? = nil,
        progress: @escaping @Sendable (InstallStage) -> Void = { _ in }
    ) async throws {
        try await UpdateInstaller.performInstall(
            downloadURL: downloadURL, installedAppURL: installedAppURL, expectedVersion: version,
            expectedTeamIdentifier: team, stagingRoot: try staging ?? folder("staging"), fileSystem: fileSystem,
            processRunner: runner, downloader: LocalDownloader(zip: zip, checksums: checksums, root: root),
            relauncher: relauncher, progress: progress)
    }
}

/// Serves a local ZIP for the archive URL and the given text (or a failure) for `checksums.txt`.
struct LocalDownloader: UpdateAssetDownloader {
    let zip: URL
    let checksums: String?
    let root: URL

    func download(from url: URL) async throws -> URL {
        let target = root.appendingPathComponent("download-\(UUID().uuidString)")
        if url.lastPathComponent == "checksums.txt" {
            guard let checksums else { throw UpdateInstallError.downloadFailed }
            try checksums.write(to: target, atomically: true, encoding: .utf8)
        } else {
            try FileManager.default.copyItem(at: zip, to: target)
        }
        return target
    }
}

/// Runs the real `ditto` and answers the signature tools from fields, recording every call.
final class FixtureRunner: UpdateProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var dittoStatus: Int32 = -1  // -1: run the real ditto
    var verifyStatus: Int32 = 0
    var requirementStatus: Int32 = 0
    var gatekeeperStatus: Int32 = 0
    var teamIdentifierOutput = "TeamIdentifier=ABCDE12345"

    var calls: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func ran(_ tool: String) -> Bool { calls.contains { $0.first == tool } }

    func run(_ launchPath: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        lock.lock()
        recorded.append([launchPath] + arguments)
        lock.unlock()
        switch launchPath {
        case "/usr/bin/ditto":
            if dittoStatus >= 0 { return (dittoStatus, "") }
            return try DefaultUpdateProcessRunner().run(launchPath, arguments)
        case "/usr/bin/codesign":
            if arguments.contains("-R") { return (requirementStatus, "") }
            if arguments.contains("--verify") { return (verifyStatus, "") }
            if arguments.contains("-dvv") { return (0, teamIdentifierOutput) }
            return (0, "")
        case "/usr/sbin/spctl":
            return (gatekeeperStatus, "")
        default:
            return (0, "")
        }
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func add(_ event: String) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }
}

final class RecordingRelauncher: AppRelauncher, @unchecked Sendable {
    struct Refused: Error {}
    var fail = false
    var log = EventLog()
    private let lock = NSLock()
    private var url: URL?
    var relaunched: URL? {
        lock.lock()
        defer { lock.unlock() }
        return url
    }

    func relaunch(appURL: URL) async throws {
        log.add("relaunch")
        if fail { throw Refused() }
        lock.withLock { url = appURL }
    }
}

/// Pretends to move and delete (nothing on disk changes), fails chosen moves, and says what
/// identity the "installed" app has after the pretend swap.
final class ScriptedFileSystem: UpdateFileSystem, @unchecked Sendable {
    let installedPath: String
    var log = EventLog()
    var writable = true
    /// 1-based numbers of the `moveItem` calls that throw.
    var failingMoves: Set<Int> = []
    var installedIdentity: UpdateBundleIdentity? = UpdateBundleIdentity(identifier: "com.symaira.desktop", version: "0.14.0")
    private let lock = NSLock()
    private var existing: Set<String>
    private(set) var moves: [(src: URL, dst: URL)] = []
    private(set) var removed: [URL] = []

    init(installed: URL) {
        installedPath = installed.path
        existing = [installed.path]
    }

    func fileExists(atPath path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return existing.contains(path)
    }

    func isWritableFile(atPath path: String) -> Bool { writable }

    func moveItem(at src: URL, to dst: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        moves.append((src, dst))
        log.add("move \(src.lastPathComponent) -> \(dst.lastPathComponent)")
        if failingMoves.contains(moves.count) { throw CocoaError(.fileWriteUnknown) }
        existing.remove(src.path)
        existing.insert(dst.path)
    }

    func removeItem(at url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        removed.append(url)
        log.add("remove \(url.lastPathComponent)")
        existing.remove(url.path)
    }

    func bundleIdentity(of appURL: URL) -> UpdateBundleIdentity? {
        appURL.path == installedPath ? installedIdentity : DefaultUpdateFileSystem().bundleIdentity(of: appURL)
    }
}

final class StageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [InstallStage] = []
    var stages: [InstallStage] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func record(_ stage: InstallStage) {
        lock.lock()
        stored.append(stage)
        lock.unlock()
    }
}

extension XCTestCase {
    /// Runs the body and returns the `UpdateInstallError` it throws, failing on anything else.
    func installError(
        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
    ) async -> UpdateInstallError? {
        do {
            try await body()
            XCTFail("expected an UpdateInstallError", file: file, line: line)
            return nil
        } catch let error as UpdateInstallError {
            return error
        } catch {
            XCTFail("unexpected error: \(error)", file: file, line: line)
            return nil
        }
    }
}
