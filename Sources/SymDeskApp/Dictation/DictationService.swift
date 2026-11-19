import AVFoundation
import AppKit
import ApplicationServices
import Combine
import Foundation
import SymDictationCore
import SymMeetCapture

/// What the system currently grants, asked without ever prompting.
@MainActor
protocol DictationPermissions: AnyObject {
    func microphoneStatus() -> AVAuthorizationStatus
    func accessibilityTrusted() -> Bool
    /// Shows the system microphone prompt (only while the status is undetermined).
    func requestMicrophone() async
}

@MainActor
final class SystemDictationPermissions: DictationPermissions {
    private let service: CapturePermissionService

    init(service: CapturePermissionService = CapturePermissionService()) {
        self.service = service
    }

    func microphoneStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func accessibilityTrusted() -> Bool { AXIsProcessTrusted() }

    func requestMicrophone() async {
        _ = await service.requestMicrophoneAccess()
    }
}

/// Loads the speech engine and its model. Injected so tests never download one.
typealias DictationEngineLoading =
    @MainActor (DictationEngineChoice, @escaping @Sendable (Double) -> Void) async throws
    -> any DictationTranscriber

/// Owns push-to-talk dictation inside the Desktop app: permissions, model, hotkey and controller.
///
/// Dictation is opt-in. While it is off nothing runs: no event tap, no engine, no microphone.
/// Only the local user switches it on, from Settings; no MCP tool, CLI command, URL, intent or
/// agent profile reaches this class (`DictationIsolationTests`).
///
/// Permissions are requested when the user enables dictation or presses an Allow button, never
/// at launch: `resumeIfEnabled()` only re-arms dictation when everything it needs is already
/// granted to this app.
@MainActor
final class DictationService: ObservableObject {
    enum Status: Equatable {
        case off
        case needsMicrophone
        case preparingModel(progress: Double)
        case needsAccessibility
        case ready
        case failed(String)
    }

    @Published private(set) var status: Status = .off

    private let settings: DictationSettings
    private let permissions: any DictationPermissions
    private let loadEngine: DictationEngineLoading
    private let presenter = DictationPanelPresenter()
    private let recorder = DictationMicRecorder()
    private let environment = SystemDictationEnvironment()
    private let pasteboard = SystemDictationPasteboard()
    private let keyboard = CGEventDictationKeyboard()
    private lazy var inserter = DictationInserter(
        policy: InsertionPolicy(alwaysType: settings.alwaysType),
        pasteboard: pasteboard, keyboard: keyboard)

    private var monitor: GlobalHotkeyMonitor?
    private var controller: DictationController?
    private var transcriber: (any DictationTranscriber)?
    private var loadedEngine: DictationEngineChoice?
    private var startTask: Task<Void, Never>?
    private var accessibilityPoll: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        settings: DictationSettings,
        permissions: any DictationPermissions = SystemDictationPermissions(),
        loadEngine: @escaping DictationEngineLoading = { choice, progress in
            try await DictationEngineLoader.load(choice, progress: progress)
        }
    ) {
        self.settings = settings
        self.permissions = permissions
        self.loadEngine = loadEngine
        settings.$hotkey
            .dropFirst()
            .sink { [weak self] hotkey in self?.monitor?.setHotkey(hotkey) }
            .store(in: &cancellables)
        settings.$alwaysType
            .dropFirst()
            .sink { [weak self] value in self?.inserter.policy.alwaysType = value }
            .store(in: &cancellables)
        settings.$engine
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.settings.isEnabled else { return }
                self.restart(prompting: false)
            }
            .store(in: &cancellables)
    }

    /// Called once at launch: re-arms dictation only if the user switched it on earlier and
    /// the system already grants everything it needs. It never shows a permission prompt and
    /// never downloads a model before the permissions are there.
    func resumeIfEnabled() {
        if settings.isEnabled { restart(prompting: false) }
    }

    /// The user's switch in Settings. Enabling is the moment permissions are requested.
    func setEnabled(_ enabled: Bool) {
        settings.isEnabled = enabled
        if enabled { restart(prompting: true) } else { stop() }
    }

    /// Re-checks permissions after the user came back from System Settings. A model
    /// download in progress is left alone.
    func recheck() {
        guard settings.isEnabled else { return }
        switch status {
        case .needsMicrophone, .needsAccessibility, .failed:
            restart(prompting: false)
        case .off, .preparingModel, .ready:
            break
        }
    }

    /// Button "Allow Microphone": the system prompt while undetermined, otherwise the pane.
    func requestMicrophone() {
        if permissions.microphoneStatus() == .notDetermined {
            restart(prompting: true)
        } else {
            openPrivacySettings(pane: "Privacy_Microphone")
        }
    }

    /// Button "Allow Accessibility": the system prompt for Accessibility.
    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openPrivacySettings(pane: String) {
        let url = "x-apple.systempreferences:com.apple.preference.security?\(pane)"
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Lifecycle

    private func restart(prompting: Bool) {
        stop(keepSetting: true)
        startTask = Task { [weak self] in await self?.start(prompting: prompting) }
    }

    private func stop(keepSetting: Bool = false) {
        startTask?.cancel()
        startTask = nil
        accessibilityPoll?.cancel()
        accessibilityPoll = nil
        monitor?.stop()
        monitor = nil
        controller?.shutdown()
        controller = nil
        presenter.tearDown()
        if !keepSetting {
            transcriber = nil
            loadedEngine = nil
            status = .off
        }
    }

    private func start(prompting: Bool) async {
        // 1. Microphone: a prompt only when the user asked for it, a clear status otherwise.
        var micStatus = permissions.microphoneStatus()
        if micStatus == .notDetermined, prompting {
            await permissions.requestMicrophone()
            micStatus = permissions.microphoneStatus()
        }
        guard !Task.isCancelled else { return }
        guard micStatus == .authorized else {
            status = .needsMicrophone
            return
        }

        // 2. Without a user action (launch, returning to the app) nothing is downloaded
        //    until Accessibility is granted as well.
        if !prompting, !permissions.accessibilityTrusted() {
            status = .needsAccessibility
            pollForAccessibility()
            return
        }

        // 3. Model: downloaded on first enable, with visible progress.
        if transcriber == nil || loadedEngine != settings.engine {
            status = .preparingModel(progress: 0)
            do {
                let loaded = try await loadEngine(settings.engine) { [weak self] value in
                    Task { @MainActor in
                        guard let self, case .preparingModel = self.status else { return }
                        self.status = .preparingModel(progress: value)
                    }
                }
                guard !Task.isCancelled else { return }
                transcriber = loaded
                loadedEngine = settings.engine
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
                return
            }
        }
        guard !Task.isCancelled, let transcriber else { return }

        // 4. Accessibility: needed for the key tap and for inserting text.
        guard installHotkey(transcriber: transcriber) else {
            status = .needsAccessibility
            pollForAccessibility()
            return
        }
        status = .ready
    }

    private func installHotkey(transcriber: any DictationTranscriber) -> Bool {
        // The tap cannot exist without Accessibility; do not even try to create one.
        guard permissions.accessibilityTrusted() else { return false }
        let monitor = GlobalHotkeyMonitor(hotkey: settings.hotkey)
        let controller = DictationController(
            recorder: recorder,
            transcriber: transcriber,
            pipelineProvider: { [settings] in
                // Re-read the vault per dictation so edits to the Markdown files apply immediately.
                DictationPipeline(vocabulary: settings.vaultLoader().loadVocabulary().value)
            },
            environment: environment,
            inserter: inserter,
            presenter: presenter)
        monitor.isDictationActive = { [weak controller] in controller?.isActive ?? false }
        monitor.onGestureEvent = { [weak controller] event in controller?.handle(event) }
        guard monitor.start() else { return false }
        self.monitor = monitor
        self.controller = controller
        return true
    }

    private func pollForAccessibility() {
        accessibilityPoll?.cancel()
        accessibilityPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.permissions.accessibilityTrusted() else { continue }
                self.accessibilityPoll = nil
                if let transcriber = self.transcriber, self.installHotkey(transcriber: transcriber) {
                    self.status = .ready
                } else {
                    // No model yet: run the whole sequence, which now passes the check.
                    self.restart(prompting: false)
                }
                return
            }
        }
    }
}
