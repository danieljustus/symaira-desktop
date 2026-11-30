import AVFoundation
import AppKit
import SymDictationCore
import XCTest

@testable import SymDesk

/// The launch rule: dictation resumes only when everything it needs is already granted, and
/// nothing is ever prompted for at launch. All permissions and the engine are fakes; no event
/// tap is created and no model is loaded.
@MainActor
final class DictationServiceTests: XCTestCase {
    private final class FakePermissions: DictationPermissions {
        var mic: AVAuthorizationStatus
        var accessibility: Bool
        var micAfterRequest: AVAuthorizationStatus = .authorized
        private(set) var microphoneRequests = 0
        private(set) var microphoneChecks = 0
        private(set) var accessibilityChecks = 0

        init(mic: AVAuthorizationStatus, accessibility: Bool) {
            self.mic = mic
            self.accessibility = accessibility
        }

        func microphoneStatus() -> AVAuthorizationStatus {
            microphoneChecks += 1
            return mic
        }

        func accessibilityTrusted() -> Bool {
            accessibilityChecks += 1
            return accessibility
        }

        func requestMicrophone() async {
            microphoneRequests += 1
            mic = micAfterRequest
        }
    }

    @MainActor
    private final class LoaderProbe {
        private(set) var calls = 0
        func load() async throws -> any DictationTranscriber {
            calls += 1
            // Never returns on its own: the test cancels it. Keeps the service in
            // "preparing model" and away from the event tap.
            try await Task.sleep(for: .seconds(120))
            throw CancellationError()
        }
    }

    private struct FakeTranscriber: DictationTranscriber {
        func transcribe(samples: [Float]) async throws -> String { "text" }
    }

    private struct LoadFailure: LocalizedError {
        var errorDescription: String? { "The model download failed." }
    }

    /// A loader that ignores cancellation, like the real download: it ends only when released.
    @MainActor
    private final class GatedLoader {
        private(set) var calls: [DictationEngineChoice] = []
        private(set) var active = 0
        private(set) var maxActive = 0
        private var gates: [CheckedContinuation<Void, Never>] = []
        var waiting: Int { gates.count }

        func load(_ engine: DictationEngineChoice) async throws -> any DictationTranscriber {
            calls.append(engine)
            active += 1
            maxActive = max(maxActive, active)
            await withCheckedContinuation { gates.append($0) }
            active -= 1
            return FakeTranscriber()
        }

        func releaseAll() {
            let pending = gates
            gates = []
            for gate in pending { gate.resume() }
        }
    }

    @MainActor
    private final class ProgressReports {
        var items: [@Sendable (Double) -> Void] = []
    }

    /// Fails `failures` times, then succeeds.
    @MainActor
    private final class FlakyLoader {
        var failures: Int
        private(set) var calls = 0
        init(failures: Int) { self.failures = failures }

        func load() async throws -> any DictationTranscriber {
            calls += 1
            if failures > 0 {
                failures -= 1
                throw LoadFailure()
            }
            return FakeTranscriber()
        }
    }

    @MainActor
    private final class FakeMonitor: HotkeyMonitoring {
        var onGestureEvent: ((DictationGestureEvent) -> Void)?
        var isDictationActive: () -> Bool = { false }
        private(set) var starts = 0
        private(set) var stops = 0
        func setHotkey(_ hotkey: DictationHotkey) {}
        func start() -> Bool {
            starts += 1
            return true
        }
        func stop() { stops += 1 }
    }

    /// Hands out monitors and remembers them: no event tap is ever created.
    @MainActor
    private final class MonitorBook {
        private(set) var made: [FakeMonitor] = []
        func make(_ hotkey: DictationHotkey) -> any HotkeyMonitoring {
            let monitor = FakeMonitor()
            made.append(monitor)
            return monitor
        }
    }

    private func makeDefaults(enabled: Bool) -> UserDefaults {
        let name = IsolatedDefaults.domain("dictation-service")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(enabled, forKey: "dictation.enabled")
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func make(
        enabled: Bool, permissions: FakePermissions, probe: LoaderProbe? = nil,
        monitors: MonitorBook = MonitorBook(), center: NotificationCenter = NotificationCenter(),
        schedule: AccessibilityPollSchedule = AccessibilityPollSchedule(),
        defaults: UserDefaults? = nil
    ) -> (service: DictationService, settings: DictationSettings, probe: LoaderProbe) {
        let probe = probe ?? LoaderProbe()
        let settings = DictationSettings(defaults: defaults ?? makeDefaults(enabled: enabled))
        let service = DictationService(
            settings: settings, permissions: permissions,
            loadEngine: { _, _ in try await probe.load() },
            makeMonitor: { monitors.make($0) }, notificationCenter: center, pollSchedule: schedule)
        return (service, settings, probe)
    }

    private func makeService(
        permissions: FakePermissions, monitors: MonitorBook, center: NotificationCenter = NotificationCenter(),
        schedule: AccessibilityPollSchedule = AccessibilityPollSchedule(),
        load: @escaping @MainActor (DictationEngineChoice) async throws -> any DictationTranscriber
    ) -> (service: DictationService, settings: DictationSettings) {
        let settings = DictationSettings(defaults: makeDefaults(enabled: false))
        let service = DictationService(
            settings: settings, permissions: permissions,
            loadEngine: { engine, _ in try await load(engine) },
            makeMonitor: { monitors.make($0) }, notificationCenter: center, pollSchedule: schedule)
        addTeardownBlock { @MainActor in service.setEnabled(false) }
        return (service, settings)
    }

    private func waitUntil(
        _ description: String, timeout: TimeInterval = 5, _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "timed out: \(description)")
    }

    private func settle(
        _ service: DictationService, until condition: (DictationService.Status) -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(service.status), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testResumeDoesNothingWhileDictationIsOff() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let (service, _, probe) = make(enabled: false, permissions: permissions)
        service.resumeIfEnabled()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.status, .off)
        XCTAssertEqual(permissions.microphoneChecks, 0, "nothing is even checked while off")
        XCTAssertEqual(permissions.microphoneRequests, 0)
        XCTAssertEqual(probe.calls, 0)
    }

    func testResumeNeverPromptsForAnUndeterminedMicrophone() async {
        let permissions = FakePermissions(mic: .notDetermined, accessibility: false)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { $0 == .needsMicrophone }
        XCTAssertEqual(service.status, .needsMicrophone)
        XCTAssertEqual(permissions.microphoneRequests, 0, "no prompt at launch")
        XCTAssertEqual(probe.calls, 0)
        service.setEnabled(false)
    }

    func testResumeWithADeniedMicrophoneStaysOff() async {
        let permissions = FakePermissions(mic: .denied, accessibility: true)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { $0 == .needsMicrophone }
        XCTAssertEqual(service.status, .needsMicrophone)
        XCTAssertEqual(permissions.microphoneRequests, 0)
        XCTAssertEqual(probe.calls, 0)
        service.setEnabled(false)
    }

    /// The case after migrating from the agent: enabled, but Accessibility belongs to the old
    /// app identity. Nothing is downloaded and nothing is prompted.
    func testResumeWithoutAccessibilityWaitsAndDownloadsNothing() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: false)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { $0 == .needsAccessibility }
        XCTAssertEqual(service.status, .needsAccessibility)
        XCTAssertEqual(permissions.microphoneRequests, 0)
        XCTAssertEqual(probe.calls, 0, "no model is loaded before the permissions are there")
        service.setEnabled(false)
        XCTAssertEqual(service.status, .off)
    }

    func testResumeWithEverythingGrantedStartsThePreparation() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { if case .preparingModel = $0 { true } else { false } }
        XCTAssertEqual(probe.calls, 1)
        XCTAssertEqual(permissions.microphoneRequests, 0)
        service.setEnabled(false)
        XCTAssertEqual(service.status, .off)
    }

    /// Enabling is the moment the microphone prompt may appear.
    func testEnablingIsTheMomentThePromptIsAllowed() async {
        let permissions = FakePermissions(mic: .notDetermined, accessibility: false)
        let (service, settings, probe) = make(enabled: false, permissions: permissions)
        service.setEnabled(true)
        XCTAssertTrue(settings.isEnabled)
        await settle(service) { if case .preparingModel = $0 { true } else { false } }
        XCTAssertEqual(permissions.microphoneRequests, 1)
        XCTAssertEqual(probe.calls, 1)
        service.setEnabled(false)
        XCTAssertFalse(settings.isEnabled)
    }

    func testRecheckLeavesARunningModelPreparationAlone() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { if case .preparingModel = $0 { true } else { false } }
        service.recheck()
        service.recheck()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(probe.calls, 1, "returning to the app must not restart the download")
        service.setEnabled(false)
    }

    func testRecheckAfterGrantingTheMicrophoneContinues() async {
        let permissions = FakePermissions(mic: .denied, accessibility: true)
        let (service, _, probe) = make(enabled: true, permissions: permissions)
        service.resumeIfEnabled()
        await settle(service) { $0 == .needsMicrophone }
        permissions.mic = .authorized
        service.recheck()
        await settle(service) { if case .preparingModel = $0 { true } else { false } }
        XCTAssertEqual(probe.calls, 1)
        service.setEnabled(false)
    }

    // MARK: - Failed model load (I-3)

    func testRetryRunsTheLoadAgainWithoutAnyPrompt() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let monitors = MonitorBook()
        let loader = FlakyLoader(failures: 1)
        let (service, _) = makeService(permissions: permissions, monitors: monitors) { _ in
            try await loader.load()
        }
        service.setEnabled(true)
        await settle(service) { if case .failed = $0 { true } else { false } }
        guard case .failed(let message) = service.status else {
            return XCTFail("expected failed, got \(service.status)")
        }
        XCTAssertEqual(message, "The model download failed.")
        XCTAssertEqual(loader.calls, 1)

        service.retry()
        await settle(service) { $0 == .ready }
        XCTAssertEqual(service.status, .ready)
        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(permissions.microphoneRequests, 0, "retrying is not a prompt")
        XCTAssertEqual(monitors.made.count, 1)
        XCTAssertEqual(monitors.made.first?.starts, 1)
    }

    func testRetryDoesNothingUnlessTheLoadFailed() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let (service, _, probe) = make(enabled: false, permissions: permissions)
        service.retry()
        XCTAssertEqual(service.status, .off)
        XCTAssertEqual(probe.calls, 0, "off stays off")

        let (running, _, runningProbe) = make(enabled: true, permissions: permissions)
        running.resumeIfEnabled()
        await settle(running) { if case .preparingModel = $0 { true } else { false } }
        running.retry()
        running.retry()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runningProbe.calls, 1, "a load in progress is not restarted")
        running.setEnabled(false)
    }

    // MARK: - One load at a time (M-1)

    func testTurningOffAndOnNeverRunsTwoLoadsAtOnce() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let monitors = MonitorBook()
        let loader = GatedLoader()
        addTeardownBlock { @MainActor in loader.releaseAll() }
        let (service, _) = makeService(permissions: permissions, monitors: monitors) { engine in
            try await loader.load(engine)
        }
        service.setEnabled(true)
        await waitUntil("first load running") { loader.waiting == 1 }

        service.setEnabled(false)
        service.setEnabled(true)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(loader.calls, [.parakeet], "the second start waits for the first load to end")
        XCTAssertEqual(loader.maxActive, 1)

        loader.releaseAll()
        await waitUntil("second load running") { loader.waiting == 1 }
        XCTAssertEqual(loader.calls, [.parakeet, .parakeet])
        XCTAssertEqual(loader.maxActive, 1, "never two loads at once")

        loader.releaseAll()
        await settle(service) { $0 == .ready }
        XCTAssertEqual(service.status, .ready)
        XCTAssertEqual(loader.maxActive, 1)
        XCTAssertEqual(monitors.made.count, 1)
    }

    func testSwitchingTheEngineBackJoinsTheLoadInFlight() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let monitors = MonitorBook()
        let loader = GatedLoader()
        addTeardownBlock { @MainActor in loader.releaseAll() }
        let (service, settings) = makeService(permissions: permissions, monitors: monitors) { engine in
            try await loader.load(engine)
        }
        service.setEnabled(true)
        await waitUntil("parakeet loading") { loader.waiting == 1 }

        settings.engine = .whisperKit
        await waitUntil("whisperKit loading") { loader.waiting == 2 }
        settings.engine = .parakeet
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(loader.calls, [.parakeet, .whisperKit], "parakeet is joined, not loaded twice")

        loader.releaseAll()
        await settle(service) { $0 == .ready }
        XCTAssertEqual(service.status, .ready)
        XCTAssertEqual(loader.calls, [.parakeet, .whisperKit])
    }

    func testAStaleLoadDoesNotReportProgressIntoANewRun() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let monitors = MonitorBook()
        let reports = ProgressReports()
        let settings = DictationSettings(defaults: makeDefaults(enabled: false))
        let service = DictationService(
            settings: settings, permissions: permissions,
            loadEngine: { _, progress in
                reports.items.append(progress)
                try await Task.sleep(for: .seconds(120))
                throw CancellationError()
            },
            makeMonitor: { monitors.make($0) }, notificationCenter: NotificationCenter())
        addTeardownBlock { @MainActor in service.setEnabled(false) }
        service.setEnabled(true)
        await waitUntil("parakeet loading") { reports.items.count == 1 }

        settings.engine = .whisperKit
        await waitUntil("whisperKit loading") { reports.items.count == 2 }
        // The parakeet load reports late: it must not move the whisperKit progress.
        reports.items[0](0.9)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(service.status, .preparingModel(progress: 0))
        reports.items[1](0.4)
        await settle(service) { $0 == .preparingModel(progress: 0.4) }
        XCTAssertEqual(service.status, .preparingModel(progress: 0.4))
    }

    // MARK: - One monitor (M-2)

    func testInstallingAgainStopsThePreviousMonitor() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let monitors = MonitorBook()
        let (service, _) = makeService(permissions: permissions, monitors: monitors) { _ in
            FakeTranscriber()
        }
        service.setEnabled(true)
        await settle(service) { $0 == .ready }
        XCTAssertEqual(monitors.made.count, 1)

        XCTAssertTrue(service.installHotkey(transcriber: FakeTranscriber()))
        XCTAssertEqual(monitors.made.count, 2)
        XCTAssertEqual(monitors.made[0].stops, 1, "the first monitor was stopped, not abandoned")
        XCTAssertEqual(monitors.made[1].starts, 1)
        XCTAssertEqual(monitors.made[1].stops, 0)

        service.setEnabled(false)
        XCTAssertEqual(monitors.made[1].stops, 1)
    }

    // MARK: - Accessibility polling (M-6)

    func testThePollGivesUpAfterItsScheduleAndReturningToTheAppAsksAgain() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: false)
        let monitors = MonitorBook()
        let center = NotificationCenter()
        var schedule = AccessibilityPollSchedule(interval: 1, maxDuration: 5)
        schedule.sleep = { _ in try? await Task.sleep(for: .milliseconds(2)) }
        let (service, _) = makeService(
            permissions: permissions, monitors: monitors, center: center, schedule: schedule
        ) { _ in FakeTranscriber() }
        service.setEnabled(true)
        // setEnabled is the user's enable flow: the model loads first, then Accessibility is missing.
        await settle(service) { $0 == .needsAccessibility }
        try? await Task.sleep(for: .milliseconds(200))
        let settled = permissions.accessibilityChecks
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(permissions.accessibilityChecks, settled, "the poll ended: no check forever")
        XCTAssertEqual(settled, 1 + 5, "one check by the install, then one per tick of the schedule")

        permissions.accessibility = true
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settle(service) { $0 == .ready }
        XCTAssertEqual(service.status, .ready, "coming back to the app re-checks")
        let after = permissions.accessibilityChecks
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(permissions.accessibilityChecks, after, "granted: nothing polls any more")
    }

    func testThePollInstallsTheKeyAsSoonAsAccessibilityArrives() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: false)
        let monitors = MonitorBook()
        var schedule = AccessibilityPollSchedule(interval: 1, maxDuration: 2_000)
        schedule.sleep = { _ in try? await Task.sleep(for: .milliseconds(5)) }
        let (service, _) = makeService(
            permissions: permissions, monitors: monitors, schedule: schedule
        ) { _ in FakeTranscriber() }
        service.setEnabled(true)
        await settle(service) { $0 == .needsAccessibility }
        XCTAssertEqual(monitors.made.count, 0)

        permissions.accessibility = true
        await settle(service) { $0 == .ready }
        XCTAssertEqual(service.status, .ready)
        XCTAssertEqual(monitors.made.count, 1)
    }

    func testReturningToTheAppRechecksAMissingMicrophone() async {
        let permissions = FakePermissions(mic: .denied, accessibility: true)
        let center = NotificationCenter()
        let (service, _, probe) = make(enabled: true, permissions: permissions, center: center)
        service.resumeIfEnabled()
        await settle(service) { $0 == .needsMicrophone }
        permissions.mic = .authorized
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settle(service) { if case .preparingModel = $0 { true } else { false } }
        XCTAssertEqual(probe.calls, 1)
        service.setEnabled(false)
    }

    // MARK: - Nothing arms itself after a migration (M-3)

    func testAMigrationHintNeverArmsDictationAtLaunch() async {
        let permissions = FakePermissions(mic: .authorized, accessibility: true)
        let defaults = makeDefaults(enabled: false)
        defaults.set(true, forKey: "dictation.migration.wasEnabled")
        let (service, settings, probe) = make(
            enabled: false, permissions: permissions, defaults: defaults)
        XCTAssertTrue(settings.migrationHintPending, "the hint is there, and only a hint")
        service.resumeIfEnabled()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.status, .off)
        XCTAssertEqual(permissions.microphoneChecks, 0)
        XCTAssertEqual(permissions.accessibilityChecks, 0)
        XCTAssertEqual(probe.calls, 0)
    }
}
