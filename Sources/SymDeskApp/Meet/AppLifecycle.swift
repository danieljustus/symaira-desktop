import AppKit
import SwiftUI

// App lifecycle for in-process recording: the menu bar item, keeping the app
// running while it is needed, and the quit confirmation. Ported from the Meet
// agent's `AppDelegate` (meet/Sources/SymMeetAgent/SymMeetAgentApp.swift).
//
// The Dock policy stays regular (no accessory mode), there is no login item and
// no helper process. Nothing here starts, confirms, pauses or stops a recording.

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

    /// The menu bar item exists while a capture is active or paused, or while
    /// the user turned the setting on.
    static func menuBarItemInserted(recordingActive: Bool, menuBarEnabled: Bool) -> Bool {
        recordingActive || menuBarEnabled
    }

    /// The app keeps running after the last window closes exactly while the
    /// menu bar item is present; otherwise today's behaviour is unchanged.
    static func shouldTerminateAfterLastWindowClosed(
        recordingActive: Bool,
        menuBarEnabled: Bool,
        systemDefault: Bool = systemDefaultTerminatesAfterLastWindowClosed
    ) -> Bool {
        if menuBarItemInserted(recordingActive: recordingActive, menuBarEnabled: menuBarEnabled) {
            return false
        }
        return systemDefault
    }

    enum QuitDecision: Equatable {
        case terminateNow
        case confirmStopAndQuit
    }

    /// Quitting while a recording runs or is paused asks first.
    static func quitDecision(recordingActive: Bool) -> QuitDecision {
        recordingActive ? .confirmStopAndQuit : .terminateNow
    }
}

/// App-scope owner of the recorder. Created once at app level, outside any view
/// or `.task`, so a capture survives closing every window.
@MainActor
final class RecordingHost {
    static let shared = RecordingHost()

    let recorder: MeetingRecorder
    private let defaults: UserDefaults

    /// Weak: set by the main window's registration modifier.
    private(set) weak var mainWindow: NSWindow?
    /// Opens the main window group; set while a main window has been shown.
    var openMainWindow: (@MainActor () -> Void)?

    init(recorder: MeetingRecorder = MeetingRecorder(), defaults: UserDefaults = .standard) {
        self.recorder = recorder
        self.defaults = defaults
    }

    var menuBarEnabled: Bool { defaults.bool(forKey: MeetPreferenceKey.menuBarEnabled) }

    var shouldTerminateAfterLastWindowClosed: Bool {
        LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
            recordingActive: recorder.isActive, menuBarEnabled: menuBarEnabled)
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch LifecyclePolicy.quitDecision(recordingActive: host.recorder.isActive) {
        case .terminateNow:
            return .terminateNow
        case .confirmStopAndQuit:
            return confirmStopAndQuit()
        }
    }

    private func confirmStopAndQuit() -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.messageText = "Quit Symaira Desktop?"
        alert.informativeText = """
            A recording is in progress. Quitting stops it and keeps the audio \
            recorded so far.
            """
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        let recorder = host.recorder
        Task { @MainActor in
            await recorder.stop()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
