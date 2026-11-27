import SymBrainCore
import XCTest

@testable import SymDesk

/// The About block and the Agents-tab compatibility notice (module plan
/// A2.5), against stub `symdesk` and `symbrain` scripts. No real binary is
/// run, no real defaults are read and nothing outside a temp folder is written.
@MainActor
final class AboutAndCompatibilityTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        folders = []
        suites = []
        super.tearDown()
    }

    private func makeScript(_ body: String, name: String = "tool") throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "about-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let script = folder.appending(path: name)
        try "#!/bin/sh\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private func versionScript(tool: String, version: String, schema: Int) throws -> URL {
        try makeScript(
            """
            case "$1" in
            version) echo '{"tool":"\(tool)","version":"\(version)","schema_version":\(schema)}' ;;
            *) exit 64 ;;
            esac
            """, name: tool)
    }

    // MARK: - About

    func testBothToolsReportTheirVersionAndSchema() async throws {
        let desk = try versionScript(tool: "symdesk", version: "0.14.0", schema: 1)
        let brain = try versionScript(tool: "symbrain", version: "0.14.1", schema: 1)
        let model = AboutModel(locateSymdesk: { .found(desk) }, locateSymbrain: { .found(brain) })
        XCTAssertEqual(model.symdesk, .checking)
        await model.refresh()
        XCTAssertEqual(model.symdesk, .available(ToolVersion(tool: "symdesk", version: "0.14.0", schemaVersion: 1)))
        XCTAssertEqual(model.symbrain, .available(ToolVersion(tool: "symbrain", version: "0.14.1", schemaVersion: 1)))
        XCTAssertEqual(model.symdesk.displayVersion, "0.14.0")
        XCTAssertEqual(model.symbrain.displaySchema, "1")
    }

    func testEachToolHasItsOwnUnavailableStateAndOneNeverHidesTheOther() async throws {
        let brain = try versionScript(tool: "symbrain", version: "0.14.1", schema: 2)
        let model = AboutModel(
            locateSymdesk: { .unavailable("symdesk was not found.") }, locateSymbrain: { .found(brain) })
        await model.refresh()
        XCTAssertEqual(model.symdesk, .unavailable("symdesk was not found."))
        XCTAssertNil(model.symdesk.displaySchema)
        XCTAssertEqual(model.symbrain.displaySchema, "2", "a missing symdesk does not hide symbrain")

        let desk = try versionScript(tool: "symdesk", version: "0.14.0", schema: 1)
        let other = AboutModel(
            locateSymdesk: { .found(desk) }, locateSymbrain: { .notChecked("Not checked: the Agents area is hidden.") })
        await other.refresh()
        XCTAssertEqual(other.symbrain, .notChecked("Not checked: the Agents area is hidden."))
        XCTAssertEqual(other.symdesk.displayVersion, "0.14.0")
    }

    func testAToolThatFailsOrAnswersGarbageIsUnavailableWithAReason() async throws {
        let failing = try makeScript("echo boom >&2; exit 3")
        let garbage = try makeScript("echo 'not json'")
        let model = AboutModel(locateSymdesk: { .found(failing) }, locateSymbrain: { .found(garbage) })
        await model.refresh()
        for (name, state) in [("symaira", model.symdesk), ("symaira agents", model.symbrain)] {
            guard case .unavailable(let reason) = state else { return XCTFail("\(name): \(state)") }
            XCTAssertTrue(reason.hasPrefix("\(name) could not report its version"), reason)
        }
    }

    func testAToolThatNeverAnswersIsKilledAfterTheTimeoutAndReported() async throws {
        let hanging = try makeScript("exec sleep 30")
        let model = AboutModel(
            locateSymdesk: { .found(hanging) }, locateSymbrain: { .found(hanging) }, timeout: .milliseconds(400))
        let started = ContinuousClock.now
        await model.refresh()
        XCTAssertLessThan(started.duration(to: .now), .seconds(10))
        XCTAssertEqual(model.symdesk, .unavailable("symaira did not answer in time"))
        XCTAssertEqual(model.symbrain, .unavailable("symaira agents did not answer in time"))
    }

    func testSymdeskIsReportedUnavailableForAServerConnectionOrBeforeTheCoreIsUp() {
        let binary = URL(fileURLWithPath: "/x/symdesk")
        XCTAssertEqual(AboutLocator.symdesk(core: binary, isRemote: false), .found(binary))
        guard case .unavailable(let remote) = AboutLocator.symdesk(core: nil, isRemote: true) else {
            return XCTFail("expected unavailable")
        }
        XCTAssertTrue(remote.contains("Symaira Server"))
        guard case .unavailable(let missing) = AboutLocator.symdesk(core: nil, isRemote: false) else {
            return XCTFail("expected unavailable")
        }
        XCTAssertTrue(missing.contains("not found"))
    }

    // MARK: - symbrain location

    func testWithTheAgentsAreaHiddenSymbrainIsNotRunAtAll() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "ran-\(UUID().uuidString)")
        let script = try makeScript("touch '\(marker.path)'\necho '{\"tool\":\"symbrain\",\"version\":\"1\",\"schema_version\":1}'")
        defer { try? FileManager.default.removeItem(at: marker) }
        let location = BrainAboutLocation.location(areaMode: .off, override: .valid(script), resolve: { script })
        guard case .notChecked = location else { return XCTFail("expected notChecked, got \(location)") }

        let model = AboutModel(locateSymdesk: { .unavailable("x") }, locateSymbrain: { location })
        await model.refresh()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "no symbrain process may start")
        guard case .notChecked = model.symbrain else { return XCTFail("\(model.symbrain)") }
    }

    func testAnUnusableOverrideAndAMissingBinaryAreReportedNotReplaced() {
        var resolved = false
        let invalid = BrainAboutLocation.location(
            areaMode: .on, override: .invalid("No file exists at /nope."), resolve: { resolved = true; return nil })
        XCTAssertEqual(invalid, .unavailable("No file exists at /nope."))
        XCTAssertFalse(resolved, "another binary is never tried in place of the chosen path")

        guard case .unavailable(let missing) = BrainAboutLocation.location(
            areaMode: .automatic, override: .automatic, resolve: { nil })
        else { return XCTFail("expected unavailable") }
        XCTAssertTrue(missing.contains("brew install danieljustus/tap/symaira"))

        let url = URL(fileURLWithPath: "/x/symbrain")
        XCTAssertEqual(
            BrainAboutLocation.location(areaMode: .automatic, override: .automatic, resolve: { url }), .found(url))
    }

    func testTheAppVersionIsShownAsShortVersionAndBuild() {
        let text = AboutModel.appVersion(bundle: Bundle(for: Self.self))
        XCTAssertFalse(text.isEmpty)
        XCTAssertFalse(text.contains("()"))
    }

    // MARK: - Agents tab: version, schema and the mismatch notice

    func testTheStatusKeepsTheSchemaVersionOfTheLastAnswerAndDropsItOnFailure() async throws {
        let brain = try versionScript(tool: "symbrain", version: "0.14.1", schema: 1)
        let client = SymBrainClient(userOverride: brain, searchPATH: "", extraDirectories: [], bundle: nil)
        let status = AppStatus()
        XCTAssertNil(status.versionInfo)
        await status.refresh(client: client)
        XCTAssertEqual(status.state, .ready(version: "0.14.1"))
        XCTAssertEqual(status.versionInfo?.schemaVersion, 1)
        XCTAssertEqual(status.versionInfo?.version, "0.14.1")

        let broken = try makeScript("exit 3", name: "symbrain")
        let brokenClient = SymBrainClient(userOverride: broken, searchPATH: "", extraDirectories: [], bundle: nil)
        await status.refresh(client: brokenClient)
        XCTAssertNil(status.versionInfo, "a stale schema must not stay next to a failing status")
        status.markInvalidOverride("not usable")
        XCTAssertNil(status.versionInfo)
    }

    func testMatchingVersionAndSchemaGiveNoNotice() {
        XCTAssertNil(BrainCompatibility.notice(appVersion: "0.14.0", brainVersion: "0.14.0", brainSchemaVersion: 1))
        // A patch difference is the same release train.
        XCTAssertNil(BrainCompatibility.notice(appVersion: "0.14.2", brainVersion: "0.14.0", brainSchemaVersion: 1))
    }

    func testADifferentSchemaIsNamedWithBothNumbers() throws {
        let notice = try XCTUnwrap(
            BrainCompatibility.notice(appVersion: "0.14.0", brainVersion: "0.14.0", brainSchemaVersion: 2))
        XCTAssertTrue(notice.contains("schema 2"))
        XCTAssertTrue(notice.contains("reads schema 1"))
        XCTAssertFalse(notice.contains("different release"))
    }

    func testADifferentReleaseIsNamedAndBothFindingsCombine() throws {
        let release = try XCTUnwrap(
            BrainCompatibility.notice(appVersion: "0.14.0", brainVersion: "0.9.4", brainSchemaVersion: 1))
        XCTAssertTrue(release.contains("0.9.4"))
        XCTAssertTrue(release.contains("different release"))
        XCTAssertTrue(release.contains("brew upgrade symaira"))
        let both = try XCTUnwrap(
            BrainCompatibility.notice(appVersion: "0.14.0", brainVersion: "1.0.0", brainSchemaVersion: 3))
        XCTAssertTrue(both.contains("schema 3") && both.contains("different release"))
    }

    func testAVersionThatCannotBeComparedNeverRaisesAVersionNotice() {
        for dev in ["dev", "", "0.14.0-rc1", "unknown"] {
            XCTAssertNil(
                BrainCompatibility.notice(appVersion: "0.14.0", brainVersion: dev, brainSchemaVersion: 1), dev)
            XCTAssertNil(
                BrainCompatibility.notice(appVersion: dev, brainVersion: "0.14.0", brainSchemaVersion: 1), dev)
        }
    }

    // MARK: - Where it is wired (source guards)

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testTheSettingsPagesShowUpdatesAboutAndTheSchemaRow() throws {
        let general = try String(
            contentsOf: Self.root.appending(path: "Sources/SymDeskApp/UI/DeskSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(general.contains("DeskUpdatesSection(model: updates)"))
        XCTAssertTrue(general.contains("DeskAboutSection(model: about)"))
        let agents = try String(
            contentsOf: Self.root.appending(path: "Sources/SymDeskApp/Shell/AgentsSettingsPage.swift"), encoding: .utf8)
        XCTAssertTrue(agents.contains("\"JSON Schema\""))
        XCTAssertTrue(agents.contains("BrainCompatibility.notice"))
    }
}
