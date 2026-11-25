import AppKit
import SymBrainCore
import Combine
import OSLog
import SwiftUI

// App lifecycle for in-process recording: the menu bar item, keeping the app
// running while it is needed, and the quit confirmation. Ported from the Meet
// agent's `AppDelegate` (the agent was removed in D4; see git history).
//
// The Dock policy stays regular (no accessory mode), there is no login item and
// no helper process. Nothing here starts, confirms, pauses or stops a recording,
// and nothing here starts dictation or inserts text. The one dictation call is
// `applicationWillTerminate`, which only shuts it down.

/// Preference keys owned by the recording feature.
enum MeetPreferenceKey {
    /// "Show recording controls in the menu bar". Default `false`.
    static let menuBarEnabled = "meet.menuBarEnabled"
}

/// Identifier of the main window group, used to reopen it from the menu bar.
enum DeskWindowID {
    static let main = "main"
}

/// Pure decisions of the lifecycle, separate from AppKit so they can be tested
/// as a table.
enum LifecyclePolicy {
    /// What the app does today when its last window closes. `SymDeskApp` has no
    /// delegate and no terminate code, and `symairaWorkspaceWindow()` (CoreKit
    /// 0.23.0) only sets the window and toolbar style, so the SwiftUI default
    /// for a `WindowGroup` app applies: the app keeps running. That default is
    /// not verified by running the app (see docs/meet-recording-screens.md).
    static let systemDefaultTerminatesAfterLastWindowClosed = false

    /// The menu bar item exists while a capture is active or paused, while dictation is
    /// enabled, or while the user turned the setting on.
    static func menuBarItemInserted(
        recordingActive: Bool, menuBarEnabled: Bool, dictationEnabled: Bool
    ) -> Bool {
        recordingActive || menuBarEnabled || dictationEnabled
    }

    /// The app keeps running after the last window closes exactly while the
    /// menu bar item is present; otherwise today's behaviour is unchanged.
    static func shouldTerminateAfterLastWindowClosed(
        recordingActive: Bool,
        menuBarEnabled: Bool,
        dictationEnabled: Bool,
        systemDefault: Bool = systemDefaultTerminatesAfterLastWindowClosed
    ) -> Bool {
        if menuBarItemInserted(
            recordingActive: recordingActive, menuBarEnabled: menuBarEnabled,
            dictationEnabled: dictationEnabled)
        {
            return false
        }
        return systemDefault
    }

    enum QuitDecision: Equatable {
        case terminateNow
        /// Starting or stopping: do not terminate yet. Wait until the
        /// transition settles (bounded), then decide again.
        case waitForTransition
        case confirmStopAndQuit
        /// No recording, but a transcription job is running: ask before stopping it.
        case confirmStopProcessingAndQuit
    }

    /// The quit confirmation for a running transcription job.
    static let stopProcessingTitle = "Stop processing and quit?"
    /// One sentence that states the consequence (GUIDELINES ACTION-3).
    static let stopProcessingMessage =
        "Quitting stops the transcription, and the recording stays on this Mac so you can transcribe it again later."
    static let stopProcessingConfirmButton = "Stop and Quit"

    /// The quit confirmation while a recording is active. A running transcription job is stopped
    /// by the same \"Stop and Quit\", so the message names it when there is one.
    static func stopRecordingMessage(processingActive: Bool) -> String {
        processingActive
            ? "Quitting stops the recording and the running transcription, and keeps all audio on this Mac."
            : "Quitting stops the recording and keeps the audio recorded so far."
    }


    /// Upper bound for waiting on a transition and for "Stop and Quit". After
    /// it the app quits anyway and the audio stays in the staging folder.
    static let terminationTimeout: TimeInterval = 30

    /// Quitting while a recording starts or is being saved waits; while it
    /// runs or is paused asks first; with only a transcription job running it
    /// asks whether to stop that. Dictation is momentary (audio exists only
    /// while a key is held and nothing is saved), so it never delays or asks.
    /// A job does not keep the menu bar item or the app alive by itself: the
    /// two functions above take no input for it.
    static func quitDecision(
        recordingActive: Bool, transitioning: Bool = false, processingActive: Bool = false
    ) -> QuitDecision {
        if transitioning { return .waitForTransition }
        if recordingActive { return .confirmStopAndQuit }
        return processingActive ? .confirmStopProcessingAndQuit : .terminateNow
    }

    /// The user took the menu bar item away (⌘-drag): the setting follows
    /// unless a capture is running or dictation is enabled, when the item must
    /// stay (turn dictation off to let it go).
    static func menuBarEnabledAfterRemoval(
        recordingActive: Bool, dictationEnabled: Bool, current: Bool
    ) -> Bool {
        (recordingActive || dictationEnabled) ? current : false
    }
}

/// Runs an operation and gives up waiting after a timeout. The operation is
/// not cancelled: a save that overruns keeps going while the app quits.
@MainActor
enum BoundedWait {
    private final class Once {
        var done = false
    }

    /// `true` when the operation finished within `timeout` seconds.
    static func run(timeout: TimeInterval, _ operation: @escaping @MainActor () async -> Void) async
        -> Bool
    {
        await withCheckedContinuation { continuation in
            let once = Once()
            Task { @MainActor in
                await operation()
                if !once.done {
                    once.done = true
                    continuation.resume(returning: true)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeout))
                if !once.done {
                    once.done = true
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

/// The one fact the `App` scene needs from the recorder: whether a capture is
/// active. The recorder republishes its state every second while recording (the
/// elapsed time); observing it from `SymDeskApp` re-evaluated the whole scene
/// body, window content and commands included, on every tick. This object
/// changes only when `isActive` does, and the views that show the elapsed time
/// observe the recorder themselves.
@MainActor
final class RecordingActivity: ObservableObject {
    @Published private(set) var isActive: Bool
    private var subscription: AnyCancellable?

    init(recorder: MeetingRecorder) {
        isActive = recorder.state.isActive
        subscription = recorder.$state
            .map(\.isActive)
            .removeDuplicates()
            .sink { [weak self] active in
                // `state` is only ever set on the main actor.
                MainActor.assumeIsolated { self?.isActive = active }
            }
    }
}

/// App-scope owner of the recorder. Created once at app level, outside any view
/// or `.task`, so a capture survives closing every window.
@MainActor
final class RecordingHost {
    static let shared = RecordingHost()

    let recorder: MeetingRecorder
    /// Transcribes stored recordings. Created here so the recorder's stored hook can reach it
    /// without any window being open.
    let processor: MeetingProcessor
    private let defaults: UserDefaults

    /// Weak: set by the main window's registration modifier.
    private(set) weak var mainWindow: NSWindow?
    /// Opens the main window group; set while a main window has been shown.
    var openMainWindow: (@MainActor () -> Void)?

    init(
        recorder: MeetingRecorder = MeetingRecorder(),
        processor: MeetingProcessor = MeetingProcessor(),
        defaults: UserDefaults = .standard,
        dockBadge: DockBadgeArbiter = .shared
    ) {
        self.recorder = recorder
        self.processor = processor
        self.defaults = defaults
        // A stored recording is transcribed when the model is already here; otherwise it waits
        // for the user's Transcribe (`MeetingProcessor.handleStoredRecording`).
        recorder.onRecordingStored = { [weak processor] id in processor?.handleStoredRecording(id) }
        // A job started without a window or the menu bar item stays visible as a Dock badge
        // (`ProcessingIndicator`). The badge has one owner, `DockBadgeArbiter`, which also takes
        // the review count from `NotificationManager`; the feed re-evaluates the job's label when
        // the activity, a recording or one of the two menu bar preferences changes.
        dockBadgeFeed = DockBadgeFeed(
            activity: processor.$activity.eraseToAnyPublisher(),
            recordingActive: recorder.$state.map(\.isActive).eraseToAnyPublisher(),
            preferencesChanged: NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification, object: defaults)
                .map { _ in () }
                .receive(on: DispatchQueue.main)
                .eraseToAnyPublisher(),
            // The properties below are the readers, so each preference keeps one reader in this file
            // (`DictationIsolationTests` lists them).
            menuBarEnabled: { [weak self] in self?.menuBarEnabled ?? false },
            dictationEnabled: { [weak self] in self?.dictationEnabled ?? false },
            arbiter: dockBadge)
    }

    private var dockBadgeFeed: DockBadgeFeed?

    var menuBarEnabled: Bool { defaults.bool(forKey: MeetPreferenceKey.menuBarEnabled) }
    var dictationEnabled: Bool { defaults.bool(forKey: DictationPreferenceKey.enabled) }

    var shouldTerminateAfterLastWindowClosed: Bool {
        LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
            recordingActive: recorder.isActive, menuBarEnabled: menuBarEnabled,
            dictationEnabled: dictationEnabled)
    }

    func register(mainWindow window: NSWindow?) {
        if let window { mainWindow = window }
    }

    /// Brings the main window forward, opening it first when it is gone.
    /// Returns `false` when there was nothing to bring forward or open.
    @discardableResult
    func revealMainWindow(open fallback: (@MainActor () -> Void)? = nil) -> Bool {
        NSApp.activate()
        if let window = mainWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return true
        }
        if let open = fallback ?? openMainWindow {
            open()
            return true
        }
        return false
    }
}

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    private var host: RecordingHost { RecordingHost.shared }
    private let log = Logger(subsystem: "com.symaira.desktop", category: "recording")
    /// A second Quit while the first is still resolving must not start another.
    private var terminationInFlight = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationInFlight { return .terminateLater }
        let recorder = host.recorder
        let processor = host.processor
        let decision = LifecyclePolicy.quitDecision(
            recordingActive: recorder.isActive, transitioning: recorder.isTransitioning,
            processingActive: processor.isBusy)
        if decision == .terminateNow { return .terminateNow }

        terminationInFlight = true
        // A recording that finishes saving while the app waits to quit must not start a job.
        processor.holdAutoStart = true
        Task { @MainActor in
            let proceed = await resolveTermination()
            terminationInFlight = false
            if !proceed { processor.holdAutoStart = false }
            NSApplication.shared.reply(toApplicationShouldTerminate: proceed)
        }
        return .terminateLater
    }

    /// Decides again after every transition, so a start that finishes while
    /// the user waits still gets the confirmation, and a save is never cut off
    /// except by the timeout.
    private func resolveTermination() async -> Bool {
        let recorder = host.recorder
        let processor = host.processor
        let timeout = LifecyclePolicy.terminationTimeout
        while true {
            switch LifecyclePolicy.quitDecision(
                recordingActive: recorder.isActive, transitioning: recorder.isTransitioning,
                processingActive: processor.isBusy)
            {
            case .terminateNow:
                return true
            case .waitForTransition:
                let settled = await recorder.waitUntilSettled(timeout: timeout)
                if !settled {
                    logTimeout(recorder, what: "the recording to finish starting or saving")
                    return true
                }
            case .confirmStopProcessingAndQuit:
                guard confirmStopProcessing() else { return false }
                let stopped = await processor.shutdownForQuit(timeout: timeout)
                if !stopped { log.error("Quit timed out waiting for the transcription job to stop.") }
                return true
            case .confirmStopAndQuit:
                guard confirmStopAndQuit() else { return false }
                // Stops a running transcription job too, and refuses new ones.
                _ = await processor.shutdownForQuit(timeout: timeout)
                let finished = await BoundedWait.run(timeout: timeout) {
                    await recorder.stop()
                    _ = await recorder.waitUntilSettled(timeout: timeout)
                }
                if !finished { logTimeout(recorder, what: "Stop and Quit to finish") }
                return true
            }
        }
    }

    private func logTimeout(_ recorder: MeetingRecorder, what: String) {
        let path = recorder.activeStagingDirectory?.path ?? "unknown"
        log.error(
            "Quit timed out after \(LifecyclePolicy.terminationTimeout, privacy: .public) s waiting for \(what, privacy: .public). Any unsaved audio stays in \(path, privacy: .public)."
        )
    }

    private func confirmStopAndQuit() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Quit Symaira Desktop?"
        alert.informativeText = LifecyclePolicy.stopRecordingMessage(
            processingActive: host.processor.isBusy)
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmStopProcessing() -> Bool {
        let alert = NSAlert()
        alert.messageText = LifecyclePolicy.stopProcessingTitle
        alert.informativeText = LifecyclePolicy.stopProcessingMessage
        alert.addButton(withTitle: LifecyclePolicy.stopProcessingConfirmButton)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Quitting: abandon a running dictation and put the clipboard back synchronously. A paste
    /// posted a moment ago would otherwise leave the dictated text there (no quit dialog by
    /// design).
    func applicationWillTerminate(_ notification: Notification) {
        VaultPromptLifetime.application.applicationWillTerminate()
        DictationHost.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        host.shouldTerminateAfterLastWindowClosed
    }

    /// Dock click with no visible window: bring the main window back.
    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        if flag { return true }
        // Handled here when possible; otherwise let SwiftUI's default reopen run.
        return !host.revealMainWindow()
    }
}

// MARK: - Main window registration

private struct WindowReader: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ReaderView)?.onWindow = onWindow
    }

    final class ReaderView: NSView {
        var onWindow: (@MainActor (NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window)
        }
    }
}

private struct MainWindowRegistration: ViewModifier {
    let host: RecordingHost
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .background(WindowReader { host.register(mainWindow: $0) })
            .onAppear { host.openMainWindow = { openWindow(id: DeskWindowID.main) } }
    }
}

extension View {
    /// Lets the lifecycle find, raise and reopen this window group's window.
    func registersAsMainWindow(of host: RecordingHost = .shared) -> some View {
        modifier(MainWindowRegistration(host: host))
    }
}
