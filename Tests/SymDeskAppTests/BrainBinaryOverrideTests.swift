import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// The `symbrain` path override (review I2): absolute, existing, executable
/// regular file only; `~` expanded; never resolved against the working
/// directory; an unusable entry is reported and never answered by another
/// binary. All against temp files and stub scripts.
@MainActor
final class BrainBinaryOverrideTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        folders = []
        suites = []
        try await super.tearDown()
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "brain-override-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        // Resolve /var → /private/var once, so comparisons are stable.
        return folder.resolvingSymlinksInPath()
    }

    @discardableResult
    private func makeScript(
        in folder: URL, named name: String = "symbrain", mode: Int = 0o755, body: String = "exit 0"
    ) throws -> URL {
        let url = folder.appending(path: name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func makeDefaults() -> UserDefaults {
        let name = "brain-override-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    // MARK: - Validation

    func testEmptyMeansAutomatic() {
        for raw in ["", "   ", "\n", " \t\n "] {
            XCTAssertEqual(BrainBinaryOverride.validate(raw), .automatic, "'\(raw)'")
        }
    }

    func testAnExecutableFileIsValidAndSurroundingWhitespaceIsTrimmed() throws {
        let folder = try makeFolder()
        let stub = try makeScript(in: folder)
        for raw in [stub.path, "  \(stub.path)  ", "\n\(stub.path)\n", "\t\(stub.path)\r\n"] {
            XCTAssertEqual(BrainBinaryOverride.validate(raw), .valid(stub), "'\(raw)'")
        }
    }

    func testRelativePathsAreRejected() throws {
        let folder = try makeFolder()
        try makeScript(in: folder)
        let manager = FileManager.default
        let previous = manager.currentDirectoryPath
        XCTAssertTrue(manager.changeCurrentDirectoryPath(folder.path))
        defer { manager.changeCurrentDirectoryPath(previous) }
        for raw in ["symbrain", "./symbrain", "../x/symbrain", "bin/symbrain", "~other/symbrain", ".", ".."] {
            guard case .invalid(let reason) = BrainBinaryOverride.validate(raw) else {
                return XCTFail("'\(raw)' must be invalid, got \(BrainBinaryOverride.validate(raw))")
            }
            XCTAssertTrue(reason.localizedCaseInsensitiveContains("full path"), reason)
        }
    }

    func testTildeIsExpandedAgainstTheGivenHome() throws {
        let home = try makeFolder()
        let bin = home.appending(path: ".symaira/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let stub = try makeScript(in: bin)
        XCTAssertEqual(BrainBinaryOverride.validate("~/.symaira/bin/symbrain", home: home.path), .valid(stub))
        XCTAssertEqual(BrainBinaryOverride.validate(" ~/.symaira/bin/symbrain\n", home: home.path), .valid(stub))
        // A tilde that is not the home prefix is not expanded.
        XCTAssertNotNil(BrainBinaryOverride.validate("~/.symaira/bin/missing", home: home.path).reason)
    }

    func testADirectoryIsRejected() throws {
        let folder = try makeFolder()
        guard case .invalid(let reason) = BrainBinaryOverride.validate(folder.path) else {
            return XCTFail("a folder is not a program")
        }
        XCTAssertTrue(reason.contains("folder"), reason)
    }

    func testAMissingFileIsRejected() throws {
        let folder = try makeFolder()
        guard case .invalid(let reason) = BrainBinaryOverride.validate(folder.appending(path: "nope").path) else {
            return XCTFail("a missing file is invalid")
        }
        XCTAssertTrue(reason.contains("No file exists"), reason)
    }

    func testANonExecutableFileIsRejected() throws {
        let folder = try makeFolder()
        let plain = try makeScript(in: folder, named: "plain", mode: 0o644)
        guard case .invalid(let reason) = BrainBinaryOverride.validate(plain.path) else {
            return XCTFail("a file without the execute bit is invalid")
        }
        XCTAssertTrue(reason.contains("not executable"), reason)
    }

    func testADeviceIsNotARegularFile() {
        XCTAssertNotNil(BrainBinaryOverride.validate("/dev/null").reason)
    }

    func testASymlinkToAnExecutableIsAccepted() throws {
        let folder = try makeFolder()
        let stub = try makeScript(in: folder, named: "real")
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: stub)
        XCTAssertEqual(BrainBinaryOverride.validate(link.path), .valid(link))
    }

    // MARK: - The client built from it

    func testAnInvalidOverrideFindsNothingEvenWithSymbrainInTheInstallFolders() throws {
        let home = try makeFolder()
        let bin = home.appending(path: ".symaira/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try makeScript(in: bin)
        let client = BrainConnection.makeClient(overridePath: "relative/symbrain", home: home.path)
        XCTAssertNil(client.locator.userOverride)
        XCTAssertNil(client.resolveBinary(), "an unusable override is never answered by another binary")
        XCTAssertEqual(client.locator.searchPATH, "")
        XCTAssertEqual(client.locator.extraDirectories, [])
    }

    func testAMissingOverrideFileIsNotReplacedByTheInstallFolder() throws {
        let home = try makeFolder()
        let bin = home.appending(path: ".symaira/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try makeScript(in: bin)
        let missing = home.appending(path: "gone/symbrain").path
        XCTAssertNil(BrainConnection.makeClient(overridePath: missing, home: home.path).resolveBinary())
    }

    func testAValidOverrideWinsAndTheInstallFolderIsTheAbsoluteHomeOne() throws {
        let home = try makeFolder()
        let chosen = try makeScript(in: home, named: "mine")
        let client = BrainConnection.makeClient(overridePath: "  ~/mine\n", home: home.path)
        XCTAssertEqual(client.resolveBinary()?.path, chosen.path)
        XCTAssertEqual(client.locator.extraDirectories.first, home.path + "/.symaira/bin")
        XCTAssertTrue(client.locator.extraDirectories.allSatisfy { $0.hasPrefix("/") })
    }

    func testTheAutomaticClientSearchesTheAbsoluteManagedFolder() throws {
        let home = try makeFolder()
        let client = BrainConnection.makeClient(overridePath: "", home: home.path)
        XCTAssertNil(client.locator.userOverride)
        XCTAssertEqual(
            client.locator.extraDirectories,
            [home.path + "/.symaira/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        XCTAssertFalse(client.locator.searchPATH.split(separator: ":").contains { !$0.hasPrefix("/") })
    }

    // MARK: - What Settings shows

    private func connection(home: URL, defaults: UserDefaults) -> BrainConnection {
        BrainConnection(defaults: defaults, probe: AgentsProbe(defaults: defaults), home: home.path)
    }

    func testAnInvalidStoredOverrideIsReportedAndNothingRuns() async throws {
        let home = try makeFolder()
        let marker = home.appending(path: "ran")
        let bin = home.appending(path: ".symaira/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try makeScript(in: bin, body: "touch '\(marker.path)'\necho '{\"tool\":\"symbrain\",\"version\":\"1.0.0\",\"schema_version\":1}'")
        let defaults = makeDefaults()
        let brain = connection(home: home, defaults: defaults)
        brain.apply(binaryPath: "symbrain")
        XCTAssertNotNil(brain.overrideState.reason)
        await brain.refreshStatus()
        guard case .invalidOverride(let reason) = brain.status.state else {
            return XCTFail("expected invalidOverride, got \(brain.status.state)")
        }
        XCTAssertEqual(brain.status.label, "CLI path not usable")
        XCTAssertEqual(brain.status.guidance, reason, "the reason is the next step")
        XCTAssertNil(brain.resolvedBinaryPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "no other binary was run")
        // Detection reports the same reason, without starting a process.
        await brain.refreshDetection().value
        guard case .failed(let message)? = brain.probe.outcome else {
            return XCTFail("expected a failed outcome, got \(String(describing: brain.probe.outcome))")
        }
        XCTAssertTrue(message.contains("CLI path"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testAValidOverrideShowsTheResolvedAbsolutePath() async throws {
        let home = try makeFolder()
        let stub = try makeScript(
            in: home, named: "mybrain",
            body: "echo '{\"tool\":\"symbrain\",\"version\":\"4.5.6\",\"schema_version\":1}'")
        let brain = connection(home: home, defaults: makeDefaults())
        brain.apply(binaryPath: "~/mybrain")
        XCTAssertEqual(brain.overrideState, .valid(stub))
        await brain.refreshStatus()
        XCTAssertEqual(brain.resolvedBinaryPath, stub.path)
        XCTAssertEqual(brain.status.state, .ready(version: "4.5.6"))
    }

    /// The file the user chose can vanish after it was applied: the next
    /// check reports it instead of quietly running another binary.
    func testAnOverrideThatDisappearsIsReportedNotReplaced() async throws {
        let home = try makeFolder()
        let stub = try makeScript(
            in: home, named: "mybrain",
            body: "echo '{\"tool\":\"symbrain\",\"version\":\"4.5.6\",\"schema_version\":1}'")
        let brain = connection(home: home, defaults: makeDefaults())
        brain.apply(binaryPath: stub.path)
        await brain.refreshStatus()
        XCTAssertEqual(brain.status.state, .ready(version: "4.5.6"))
        try FileManager.default.removeItem(at: stub)
        await brain.refreshStatus()
        guard case .invalidOverride = brain.status.state else {
            return XCTFail("expected invalidOverride, got \(brain.status.state)")
        }
        XCTAssertNil(brain.resolvedBinaryPath)
    }

    // MARK: - Messages (A2.2 re-review N4)

    func testTheMessageForAUserHomeFormIsAccurate() {
        let result = BrainBinaryOverride.validate("~someone/bin/symbrain")
        guard case .invalid(let reason) = result else { return XCTFail("~user must be rejected") }
        XCTAssertTrue(reason.contains("/ or ~/"), reason)
        XCTAssertFalse(reason.contains("/ or ~."), "it must not promise that any ~ works: \(reason)")
        XCTAssertTrue(reason.contains("~user"), reason)
    }

    // MARK: - Settings captions (A2.2 re-review N3)

    func testNoCaptionNextToAnEmptyFieldAndNoStaleOneForAnUnusablePath() {
        let valid = BrainBinaryOverride.valid(URL(fileURLWithPath: "/bin/sh"))
        let invalid = BrainBinaryOverride.invalid("No file exists.")
        // Nothing applied: no permanent sentence.
        XCTAssertNil(AgentsSettingsPage.disabledReason(applied: "", draft: "", overrideState: .automatic))
        XCTAssertNil(AgentsSettingsPage.disabledReason(applied: "", draft: "   ", overrideState: .automatic))
        // An edit that differs from what is applied needs no reason: Apply is enabled.
        XCTAssertNil(AgentsSettingsPage.disabledReason(applied: "/bin/sh", draft: "/bin/ls", overrideState: valid))
        // Applied and usable: say why Apply Path is off.
        XCTAssertEqual(
            AgentsSettingsPage.disabledReason(applied: "/bin/sh", draft: "/bin/sh", overrideState: valid),
            "This path is already applied. Edit it to apply another.")
        // Applied but unusable: never "already applied".
        let reason = AgentsSettingsPage.disabledReason(applied: "/nope", draft: "/nope ", overrideState: invalid)
        XCTAssertEqual(reason, "This path is applied but not usable. Edit it or use Auto-Detect.")
    }
}
