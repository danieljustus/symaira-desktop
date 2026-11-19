import AVFoundation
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

        init(mic: AVAuthorizationStatus, accessibility: Bool) {
            self.mic = mic
            self.accessibility = accessibility
        }

        func microphoneStatus() -> AVAuthorizationStatus {
            microphoneChecks += 1
            return mic
        }

        func accessibilityTrusted() -> Bool { accessibility }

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

    private func makeDefaults(enabled: Bool) -> UserDefaults {
        let name = "dictation-service-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(enabled, forKey: "dictation.enabled")
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func make(
        enabled: Bool, permissions: FakePermissions, probe: LoaderProbe? = nil
    ) -> (service: DictationService, settings: DictationSettings, probe: LoaderProbe) {
        let probe = probe ?? LoaderProbe()
        let settings = DictationSettings(defaults: makeDefaults(enabled: enabled))
        let service = DictationService(
            settings: settings, permissions: permissions,
            loadEngine: { _, _ in try await probe.load() })
        return (service, settings, probe)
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
}
