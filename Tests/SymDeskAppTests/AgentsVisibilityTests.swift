import SymBrainCore
import SymairaCLIRunner
import XCTest

@testable import SymDesk

/// Detection table of the Agents area (module plan A2.2): visibility mode
/// (automatic, on, off) against what the `symbrain` probe saw (symbrain
/// missing, present without a harness, harness found, probe error, probe
/// cancelled). The probe is driven through its injected runner and an
/// in-memory defaults suite; nothing here touches the user's settings.
@MainActor
final class AgentsVisibilityTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "agents-visibility-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func found(_ names: [String] = ["Claude Code"]) -> [AgentsProbe.Harness] {
        names.map { AgentsProbe.Harness(name: $0, configFound: true) }
    }

    private enum Situation: CaseIterable {
        case symbrainMissing
        case presentNoHarness
        case harnessFound
        case probeError
        case probeCancelled

        var run: @Sendable () async throws -> [AgentsProbe.Harness] {
            switch self {
            case .symbrainMissing: { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }
            case .presentNoHarness:
                { [AgentsProbe.Harness(name: "Claude Code", configFound: false)] }
            case .harnessFound:
                { [AgentsProbe.Harness(name: "Codex CLI", configFound: true)] }
            case .probeError: { throw CLIRunnerError.executionFailed(code: 2, fullStderr: "boom") }
            case .probeCancelled: { throw CancellationError() }
            }
        }

        /// What the probe records when it started without a cached result.
        var expectedDetected: Bool { self == .harnessFound }
        var expectedOutcome: AgentsProbe.Outcome? {
            switch self {
            case .symbrainMissing: .binaryMissing
            case .presentNoHarness: .noHarness
            case .harnessFound: .detected(["Codex CLI"])
            case .probeError: .failed(formatError(CLIRunnerError.executionFailed(code: 2, fullStderr: "boom")).message)
            case .probeCancelled: nil
            }
        }
    }

    // MARK: - Detection table: mode x probe situation

    func testDetectionTableModeByProbeSituation() async {
        let modes: [(AgentsAreaMode, (Bool) -> Bool)] = [
            (.automatic, { detected in detected }),
            (.on, { _ in true }),
            (.off, { _ in false }),
        ]
        for (mode, expectVisible) in modes {
            for situation in Situation.allCases {
                let probe = AgentsProbe(defaults: makeDefaults())
                await probe.refresh(situation.run).value
                let label = "\(mode) x \(situation)"
                XCTAssertEqual(probe.detected, situation.expectedDetected, label)
                XCTAssertEqual(probe.outcome, situation.expectedOutcome, label)
                XCTAssertFalse(probe.isChecking, label)
                let visible = AreaVisibility.agentsVisible(
                    mode: mode, detected: probe.detected,
                    inside: false, wasVisible: false)
                XCTAssertEqual(visible, expectVisible(situation.expectedDetected), label)
            }
        }
    }

    /// A probe that fails or is cancelled keeps the last known result; a probe
    /// that answers (even "nothing found" or "symbrain missing") replaces it.
    func testCachedResultSurvivesErrorsAndCancellationButNotAnswers() async {
        for situation in Situation.allCases {
            let defaults = makeDefaults()
            defaults.set(true, forKey: AgentsPreferenceKey.detected)
            let probe = AgentsProbe(defaults: defaults)
            XCTAssertTrue(probe.detected)
            await probe.refresh(situation.run).value
            let keeps = situation == .probeError || situation == .probeCancelled
            XCTAssertEqual(probe.detected, keeps || situation == .harnessFound, "\(situation)")
        }
    }

    // MARK: - Cancellation and ordering

    /// The window rebuild cancels the view's task, not the probe: the probe
    /// runs in its own task and still delivers its answer.
    func testCancellingTheCallerDoesNotCancelOrFlipTheProbe() async {
        let probe = AgentsProbe(defaults: makeDefaults())
        let started = expectation(description: "probe started")
        let caller = Task { @MainActor in
            probe.refresh {
                started.fulfill()
                try await Task.sleep(for: .milliseconds(150))
                return [AgentsProbe.Harness(name: "Cursor", configFound: true)]
            }
        }
        await fulfillment(of: [started], timeout: 5)
        caller.cancel()
        let task = await caller.value
        await task.value
        XCTAssertTrue(probe.detected)
        XCTAssertEqual(probe.outcome, .detected(["Cursor"]))
    }

    /// A probe whose runner throws `CancellationError` (its task was cancelled)
    /// must not read as "symbrain unreachable".
    func testACancelledRunnerLeavesStateAndOutcomeUntouched() async {
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults)
        await probe.refresh { [AgentsProbe.Harness(name: "Codex CLI", configFound: true)] }.value
        XCTAssertEqual(probe.outcome, .detected(["Codex CLI"]))
        await probe.refresh { throw CancellationError() }.value
        XCTAssertTrue(probe.detected)
        XCTAssertEqual(probe.outcome, .detected(["Codex CLI"]))
        XCTAssertFalse(probe.isChecking)
    }

    func testTheNewestRefreshWins() async {
        let probe = AgentsProbe(defaults: makeDefaults())
        let slow = probe.refresh {
            try await Task.sleep(for: .milliseconds(300))
            return []
        }
        let fast = probe.refresh { [AgentsProbe.Harness(name: "Claude Code", configFound: true)] }
        await fast.value
        await slow.value
        XCTAssertTrue(probe.detected, "the older, slower answer must not overwrite the newer one")
        XCTAssertEqual(probe.outcome, .detected(["Claude Code"]))
    }

    func testAnUnresponsiveSymbrainEndsInAFailedOutcomeWithinTheBound() async {
        let probe = AgentsProbe(defaults: makeDefaults(), timeout: .milliseconds(50))
        let started = Date()
        // Ignores cancellation on purpose: the bound must not depend on it.
        await probe.refresh {
            await Task.detached { try? await Task.sleep(for: .seconds(2)) }.value
            return []
        }.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        guard case .failed(let message)? = probe.outcome else {
            return XCTFail("expected a failed outcome, got \(String(describing: probe.outcome))")
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("respond"), message)
        XCTAssertFalse(probe.detected)
    }

    /// Cancelling the task that waits for the probe must reach the operation:
    /// a superseded probe has to stop its process instead of running on.
    func testCancellingTheWaiterCancelsTheOperation() async {
        let observed = expectation(description: "operation saw the cancellation")
        let started = expectation(description: "operation started")
        let waiter = Task {
            try await AgentsProbe.bounded(timeout: .seconds(4)) { @Sendable () async throws -> Int in
                started.fulfill()
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    observed.fulfill()
                    throw error
                }
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 5)
        waiter.cancel()
        await fulfillment(of: [observed], timeout: 1.5)
        do {
            _ = try await waiter.value
            XCTFail("a cancelled wait must throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: - Cache and staleness

    func testTheResultIsCachedForTheNextLaunch() async {
        let defaults = makeDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let probe = AgentsProbe(defaults: defaults, now: { now })
        await probe.refresh { [AgentsProbe.Harness(name: "OpenCode", configFound: true)] }.value
        XCTAssertEqual(defaults.bool(forKey: "agents.detected"), true)
        XCTAssertEqual(defaults.object(forKey: "agents.detectedAt") as? Date, now)
        let next = AgentsProbe(defaults: defaults, now: { now })
        XCTAssertTrue(next.detected, "the first frame of the next launch is already correct")
        XCTAssertEqual(next.detectedAt, now)
    }

    func testStalenessAfterOneHour() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults, now: { now })
        XCTAssertTrue(probe.isStale, "never checked")
        defaults.set(now.addingTimeInterval(-3599), forKey: "agents.detectedAt")
        XCTAssertFalse(AgentsProbe(defaults: defaults, now: { now }).isStale)
        defaults.set(now.addingTimeInterval(-3601), forKey: "agents.detectedAt")
        XCTAssertTrue(AgentsProbe(defaults: defaults, now: { now }).isStale)
    }

    // MARK: - Classification of a real doctor report

    func testHarnessesComeFromTheDoctorReportConfigFound() throws {
        let json = """
            {"config_dir":{"path":"/c","exists":true},"data_dir":{"path":"/d","exists":true},
             "cache_dir":{"path":"/x","exists":true},
             "config":{"path":"/c/config.toml","exists":true,"parsed":true},
             "servers":[],"profiles":[],
             "harnesses":[
              {"name":"Claude Code","config_path":"/h/a","config_found":true,"config_parsed":true,
               "supports_mcp_install":true,"installed":false,"profile_exists":false,"profile_missing":false},
              {"name":"Cursor","config_path":"","config_found":false,"config_parsed":false,
               "supports_mcp_install":true,"installed":false,"profile_exists":false,"profile_missing":false}]}
            """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(BrainDoctorReport.self, from: Data(json.utf8))
        let harnesses = AgentsProbe.harnesses(in: report)
        XCTAssertEqual(
            harnesses,
            [
                AgentsProbe.Harness(name: "Claude Code", configFound: true),
                AgentsProbe.Harness(name: "Cursor", configFound: false),
            ])
        XCTAssertEqual(AgentsProbe.classify(harnesses), .detected(["Claude Code"]))
        XCTAssertEqual(AgentsProbe.classify([]), .noHarness)
    }

    // MARK: - Visibility rule

    func testVisibilityRuleWithHysteresis() {
        struct Row {
            let mode: AgentsAreaMode
            let detected: Bool
            let inside: Bool
            let wasVisible: Bool
            let visible: Bool
        }
        let table = [
            Row(mode: .automatic, detected: false, inside: false, wasVisible: false, visible: false),
            Row(mode: .automatic, detected: true, inside: false, wasVisible: false, visible: true),
            // Detection flipped to false while the user is inside Agents: stay.
            Row(mode: .automatic, detected: false, inside: true, wasVisible: true, visible: true),
            // The user left: the area goes.
            Row(mode: .automatic, detected: false, inside: false, wasVisible: true, visible: false),
            // A restored selection after a relaunch (never visible in this window): not kept.
            Row(mode: .automatic, detected: false, inside: true, wasVisible: false, visible: false),
            Row(mode: .on, detected: false, inside: false, wasVisible: false, visible: true),
            // Off hides even a detected or occupied area.
            Row(mode: .off, detected: true, inside: false, wasVisible: false, visible: false),
            Row(mode: .off, detected: true, inside: true, wasVisible: true, visible: false),
        ]
        for row in table {
            XCTAssertEqual(
                AreaVisibility.agentsVisible(
                    mode: row.mode, detected: row.detected,
                    inside: row.inside, wasVisible: row.wasVisible),
                row.visible, "\(row)")
        }
    }

    /// The Settings ▸ Agents tab is shown whenever the mode, the CLI path or
    /// the unreachable page's "Open Settings" can matter (A2.3 review I1, M8):
    /// the area is visible, the mode is on or off, `symbrain` is found, a path
    /// is set, or a harness was seen earlier in the session. Only automatic
    /// with none of that keeps today's tabs.
    func testTheSettingsTabFollowsTheAreaTheModeSymbrainThePathAndTheSession() {
        typealias Evidence = AreaVisibility.SettingsTabEvidence
        struct Row {
            let mode: AgentsAreaMode
            let areaVisible: Bool
            let evidence: Evidence
            let tab: Bool
        }
        let none = Evidence()
        let table = [
            // Today's tabs: automatic, nothing found, no path, nothing seen.
            Row(mode: .automatic, areaVisible: false, evidence: none, tab: false),
            // The area is shown.
            Row(mode: .automatic, areaVisible: true, evidence: none, tab: true),
            Row(mode: .on, areaVisible: true, evidence: none, tab: true),
            // Off keeps the way back.
            Row(mode: .off, areaVisible: false, evidence: none, tab: true),
            // M8: symbrain is installed but no harness config was found.
            Row(mode: .automatic, areaVisible: false, evidence: Evidence(symbrainFound: true), tab: true),
            // A binary path is set.
            Row(mode: .automatic, areaVisible: false, evidence: Evidence(overrideSet: true), tab: true),
            // I1: a harness was seen, then detection flipped and the area is gone
            // (or kept by the hysteresis): the tab stays.
            Row(mode: .automatic, areaVisible: false, evidence: Evidence(harnessSeenInSession: true), tab: true),
            Row(mode: .automatic, areaVisible: true, evidence: Evidence(harnessSeenInSession: true), tab: true),
        ]
        for row in table {
            XCTAssertEqual(
                AreaVisibility.agentsSettingsTabVisible(
                    mode: row.mode, areaVisible: row.areaVisible, evidence: row.evidence),
                row.tab, "\(row.mode) areaVisible=\(row.areaVisible) \(row.evidence)")
        }
        // The old two-input table still holds without evidence.
        for detected in [false, true] {
            for mode in AgentsAreaMode.allCases {
                let areaVisible = AreaVisibility.agentsVisible(
                    mode: mode, detected: detected, inside: false, wasVisible: false)
                let tab = AreaVisibility.agentsSettingsTabVisible(mode: mode, areaVisible: areaVisible)
                switch (mode, detected) {
                case (.automatic, false): XCTAssertFalse(tab, "automatic and nothing found: today's tabs")
                case (.automatic, true), (.on, _), (.off, _): XCTAssertTrue(tab, "\(mode) \(detected)")
                }
            }
        }
    }

    /// IMP-4 (coordinator ruling, A2.3 re-review): the Settings tab Agents shows
    /// when `symbrain` is found, the mode is not automatic, or a path override is
    /// set, found or not (the way out of a broken path). With none of these the
    /// default app keeps its four tabs (`docs/one-app/screens.md`, section 1).
    func testSettingsTabShowsForFoundModeNotAutomaticOrPathOverrideOnly() {
        typealias Evidence = AreaVisibility.SettingsTabEvidence
        // The hidden default: automatic, no symbrain, no path, nothing seen.
        XCTAssertFalse(AreaVisibility.agentsSettingsTabVisible(mode: .automatic, areaVisible: false, evidence: Evidence()))
        // Condition 1: symbrain is found.
        XCTAssertTrue(AreaVisibility.agentsSettingsTabVisible(
            mode: .automatic, areaVisible: false, evidence: Evidence(symbrainFound: true)))
        // Condition 2: the mode is not automatic (on, and off, which keeps the way back).
        XCTAssertTrue(AreaVisibility.agentsSettingsTabVisible(mode: .on, areaVisible: false, evidence: Evidence()))
        XCTAssertTrue(AreaVisibility.agentsSettingsTabVisible(mode: .off, areaVisible: false, evidence: Evidence()))
        // Condition 3: a path override is set; symbrain is not found (symbrainFound stays false).
        let brokenOverride = Evidence(symbrainFound: false, overrideSet: true)
        XCTAssertTrue(AreaVisibility.agentsSettingsTabVisible(mode: .automatic, areaVisible: false, evidence: brokenOverride))
    }

    func testTheModeIsReadFromDefaultsWithAutomaticAsTheDefault() {
        let defaults = makeDefaults()
        XCTAssertEqual(AgentsAreaMode.stored(in: defaults), .automatic)
        defaults.set("on", forKey: "agents.areaMode")
        XCTAssertEqual(AgentsAreaMode.stored(in: defaults), .on)
        defaults.set("nonsense", forKey: "agents.areaMode")
        XCTAssertEqual(AgentsAreaMode.stored(in: defaults), .automatic)
        XCTAssertEqual(AgentsAreaMode.allCases.map(\.rawValue), ["automatic", "on", "off"])
        XCTAssertEqual(AgentsAreaMode.allCases.map(\.title), ["Automatic", "Always Show", "Hide"])
    }
}
