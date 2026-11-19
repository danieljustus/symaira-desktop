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

/// Creates the key monitor. Injected so tests never create an event tap.
typealias DictationMonitorFactory = @MainActor (DictationHotkey) -> any HotkeyMonitoring

/// How long and how often the service looks for a newly granted Accessibility permission.
///
/// The check runs only while dictation is on and waiting for that permission, and it stops after
/// `maxDuration`: someone who has not allowed it two minutes after the prompt is not in System
/// Settings any more. Coming back to the app checks again (`recheck`), so nothing polls forever.
struct AccessibilityPollSchedule {
    var interval: TimeInterval = 1.5
    var maxDuration: TimeInterval = 120
    var sleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    var maxTicks: Int { interval > 0 ? max(1, Int(maxDuration / interval)) : 1 }
}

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

    /// One model load per engine. Cancelling a start does not stop a download that is already
    /// running (the loader is not cancellation-aware), so a later start joins that load instead
    /// of beginning a second one of the same model.
    private struct Load {
        let id: Int
        let task: Task<any DictationTranscriber, Error>
    }

    private let settings: DictationSettings
    private let permissions: any DictationPermissions
    private let loadEngine: DictationEngineLoading
    private let makeMonitor: DictationMonitorFactory
    private let pollSchedule: AccessibilityPollSchedule
    private let presenter = DictationPanelPresenter()
    private let recorder = DictationMicRecorder()
    private let environment = SystemDictationEnvironment()
    private let pasteboard = SystemDictationPasteboard()
    private let keyboard = CGEventDictationKeyboard()
    private lazy var inserter = DictationInserter(
        policy: InsertionPolicy(alwaysType: settings.alwaysType),
        pasteboard: pasteboard, keyboard: keyboard)

    private var monitor: (any HotkeyMonitoring)?
    private var controller: DictationController?
    private var transcriber: (any DictationTranscriber)?
    private var loadedEngine: DictationEngineChoice?
    private var loads: [DictationEngineChoice: Load] = [:]
    private var nextLoadID = 0
    private var startTask: Task<Void, Never>?
    private var accessibilityPoll: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        settings: DictationSettings,
        permissions: any DictationPermissions = SystemDictationPermissions(),
        loadEngine: @escaping DictationEngineLoading = { choice, progress in
            try await DictationEngineLoader.load(choice, progress: progress)
        },
        makeMonitor: @escaping DictationMonitorFactory = { GlobalHotkeyMonitor(hotkey: $0) },
        notificationCenter: NotificationCenter = .default,
        pollSchedule: AccessibilityPollSchedule = AccessibilityPollSchedule()
    ) {
        self.settings = settings
        self.permissions = permissions
        self.loadEngine = loadEngine
        self.makeMonitor = makeMonitor
        self.pollSchedule = pollSchedule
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
        // Back from System Settings (or any other app): look at the permissions again. This is
        // what ends the bounded Accessibility poll's job for good.
        notificationCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.recheck() }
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

    /// Button "Try Again" after a failed model load: the same path as returning to the app,
    /// reachable on purpose. It never prompts; a missing permission shows its own status.
    func retry() {
        guard settings.isEnabled, case .failed = status else { return }
        restart(prompting: false)
    }

    /// The app is quitting: abandon a running dictation, drop the key tap and put the user's
    /// clipboard back right away. A paste that was just posted would otherwise leave the
    /// dictated text there for the 0.4 s the inserter waits before it restores.
    func prepareForTermination() {
        stop(keepSetting: true)
        pasteboard.restoreIfPending()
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
        stopRunningHotkey()
        presenter.tearDown()
        if !keepSetting {
            // Turned off: running loads are told to stop. One that ignores that keeps going
            // until it ends; a later start waits for it instead of racing it.
            for load in loads.values { load.task.cancel() }
            transcriber = nil
            loadedEngine = nil
            status = .off
        }
    }

    /// Stops the key monitor and the controller, in that order, and forgets both.
    private func stopRunningHotkey() {
        monitor?.stop()
        monitor = nil
        controller?.shutdown()
        controller = nil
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
        let engine = settings.engine
        if transcriber == nil || loadedEngine != engine {
            status = .preparingModel(progress: 0)
            do {
                let loaded = try await loadTranscriber(for: engine)
                guard !Task.isCancelled else { return }
                transcriber = loaded
                loadedEngine = engine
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

    // MARK: - Model loading

    /// The transcriber for `engine`: joins a load that is running, waits for one that was
    /// cancelled and has not ended yet, otherwise starts one. Never two loads of one model.
    private func loadTranscriber(for engine: DictationEngineChoice) async throws -> any DictationTranscriber {
        while let existing = loads[engine] {
            if !existing.task.isCancelled { return try await existing.task.value }
            _ = try? await existing.task.value
            if loads[engine]?.id == existing.id { loads[engine] = nil }
        }
        nextLoadID += 1
        let id = nextLoadID
        let load = loadEngine
        let report = progressReporter(engine: engine, id: id)
        let task = Task { @MainActor [weak self] () async throws -> any DictationTranscriber in
            defer { self?.finishLoad(engine, id: id) }
            return try await load(engine, report)
        }
        loads[engine] = Load(id: id, task: task)
        return try await task.value
    }

    private func progressReporter(
        engine: DictationEngineChoice, id: Int
    ) -> @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor in self?.reportProgress(value, engine: engine, id: id) }
        }
    }

    private func finishLoad(_ engine: DictationEngineChoice, id: Int) {
        if loads[engine]?.id == id { loads[engine] = nil }
    }

    /// Progress of a load moves the bar only while that load is the one the user waits for.
    private func reportProgress(_ value: Double, engine: DictationEngineChoice, id: Int) {
        guard loads[engine]?.id == id, settings.engine == engine,
            case .preparingModel = status
        else { return }
        status = .preparingModel(progress: value)
    }

    // MARK: - Hotkey

    /// Internal for tests (they pass a fake monitor factory).
    func installHotkey(transcriber: any DictationTranscriber) -> Bool {
        // The tap cannot exist without Accessibility; do not even try to create one.
        guard permissions.accessibilityTrusted() else { return false }
        let monitor = makeMonitor(settings.hotkey)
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
        let presenter = self.presenter
        monitor.isDictationActive = { [weak controller] in controller?.isActive ?? false }
        monitor.onGestureEvent = { [weak controller] event in
            if event == .escape, controller?.isActive == true { presenter.noteCancelRequested() }
            controller?.handle(event)
        }
        // The previous monitor and controller go first: two taps would see every key twice.
        stopRunningHotkey()
        guard monitor.start() else { return false }
        self.monitor = monitor
        self.controller = controller
        return true
    }

    private func pollForAccessibility() {
        accessibilityPoll?.cancel()
        let schedule = pollSchedule
        accessibilityPoll = Task { [weak self] in
            var remaining = schedule.maxTicks
            while remaining > 0, !Task.isCancelled {
                await schedule.sleep(schedule.interval)
                guard let self, !Task.isCancelled else { return }
                remaining -= 1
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
            // Gave up: returning to the app checks again (`recheck`).
        }
    }
}
