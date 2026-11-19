import ApplicationServices
import CoreGraphics
import Foundation
import SymDictationCore

/// Where a key event came from, and what that decides.
///
/// Only a key press on this Mac's own keyboard may start, extend or finish a dictation. A key
/// event that another process posted (`CGEventPost`, as an automation or computer-use agent
/// does) must not: dictation records the microphone and inserts text into the focused app, so
/// a posted Fn press would let an agent make this Mac listen and type.
///
/// The criterion is the sender's process id, `.eventSourceUnixProcessID`. The system fills it
/// in for every event a process posts and leaves it at 0 for events that come from the HID
/// layer. `.eventSourceStateID` is deliberately not used: which state id a physical event
/// carries cannot be confirmed without running the tap, and a wrong guess would silence the
/// real keyboard, the worse failure. It is also exactly as forgeable as the pid.
///
/// What this does and does not give (no overclaim):
/// - It stops events posted in the ordinary way, including Desktop's own paste and typing
///   events, which never feed the gesture mapper.
/// - Remapping tools that act as a virtual HID device (Karabiner-Elements) deliver their keys
///   as hardware events, so they keep working.
/// - A process that holds Accessibility could still build an event that looks like hardware
///   (pid 0). Not granting Accessibility to agent profiles is the control that holds; this
///   check is the speed bump in front of it.
///
/// Esc is the exception that goes the safe way: cancelling is harmless, so a posted Esc may
/// cancel a dictation that is already running. It can never start one and never changes the
/// mapper state.
enum HotkeyEventOrigin {
    enum Kind: Equatable {
        case flagsChanged
        case keyDown
        case keyUp
    }

    enum Verdict: Equatable {
        /// A hardware event: give it to the gesture mapper.
        case map
        /// A posted Esc while a dictation runs: cancel it, leave the event alone.
        case cancelOnly
        /// Anything else a process posted: not ours.
        case ignore
    }

    /// Hardware events carry process id 0.
    static func isHardware(sourcePID: Int64) -> Bool {
        sourcePID == 0
    }

    static func verdict(
        kind: Kind, keyCode: UInt16, isRepeat: Bool, sourcePID: Int64, dictationActive: Bool
    ) -> Verdict {
        if isHardware(sourcePID: sourcePID) { return .map }
        if kind == .keyDown, keyCode == HotkeyEventMapper.escapeKeyCode, !isRepeat, dictationActive {
            return .cancelOnly
        }
        return .ignore
    }
}

/// What the service needs from a key monitor. The real one is `GlobalHotkeyMonitor`; tests
/// substitute one that never creates an event tap.
@MainActor
protocol HotkeyMonitoring: AnyObject {
    var onGestureEvent: ((DictationGestureEvent) -> Void)? { get set }
    var isDictationActive: () -> Bool { get set }
    func setHotkey(_ hotkey: DictationHotkey)
    func start() -> Bool
    func stop()
}

/// System-wide key observation through a CGEventTap.
///
/// An active tap (not listen-only) is used so Esc can be consumed while a dictation runs; it
/// requires the Accessibility permission. Without it `start()` returns `false` and nothing
/// else happens: no crash, no partial state.
@MainActor
final class GlobalHotkeyMonitor: HotkeyMonitoring {
    var mapper: HotkeyEventMapper
    /// Gesture events produced from key events.
    var onGestureEvent: ((DictationGestureEvent) -> Void)?
    /// Whether a dictation is recording or processing (Esc is only ours then).
    var isDictationActive: () -> Bool = { false }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// The tap's callback gets a pointer to this object. While the tap exists the monitor keeps
    /// itself alive with this retain; `stop()` ends the callbacks first and then balances it, so
    /// the pointer can never dangle, whoever drops the last reference.
    private var retainedSelf: Unmanaged<GlobalHotkeyMonitor>?

    init(hotkey: DictationHotkey) {
        mapper = HotkeyEventMapper(hotkey: hotkey)
    }

    var isRunning: Bool { tap != nil }

    func setHotkey(_ hotkey: DictationHotkey) {
        mapper = HotkeyEventMapper(hotkey: hotkey)
    }

    /// Process id of the sender of `event`; 0 for the keyboard.
    nonisolated static func sourcePID(of event: CGEvent) -> Int64 {
        event.getIntegerValueField(.eventSourceUnixProcessID)
    }

    /// Installs the tap. Returns `false` if the system refuses (missing permission).
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<GlobalHotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            // The tap's run loop source lives on the main run loop, so this runs on the main thread.
            let swallow = MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }
        let retained = Unmanaged.passRetained(self)
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback,
                userInfo: retained.toOpaque())
        else {
            retained.release()
            return false
        }
        retainedSelf = retained
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            // No callback after this line, so the retained pointer is no longer in use.
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        mapper.reset()
        // Last: this may drop the final reference to the monitor.
        retainedSelf?.release()
        retainedSelf = nil
    }

    /// Returns `true` if the event must not reach the focused application.
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Key-ups may have been missed: forget held keys, abort a running recording, re-arm.
            mapper.reset()
            if isDictationActive() { onGestureEvent?(.escape) }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let pid = Self.sourcePID(of: event)
        switch type {
        case .flagsChanged:
            return process(
                kind: .flagsChanged, keyCode: keyCode, flags: event.flags.rawValue, isRepeat: false,
                sourcePID: pid, time: ProcessInfo.processInfo.systemUptime)
        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return process(
                kind: .keyDown, keyCode: keyCode, flags: 0, isRepeat: isRepeat, sourcePID: pid,
                time: ProcessInfo.processInfo.systemUptime)
        case .keyUp:
            return process(
                kind: .keyUp, keyCode: keyCode, flags: 0, isRepeat: false, sourcePID: pid,
                time: ProcessInfo.processInfo.systemUptime)
        default:
            return false
        }
    }

    /// One key event, already read from the `CGEvent`. Returns `true` if it must not reach the
    /// focused application. Separate from `handle` so it runs without an event tap.
    func process(
        kind: HotkeyEventOrigin.Kind, keyCode: UInt16, flags: UInt64, isRepeat: Bool,
        sourcePID: Int64, time: TimeInterval
    ) -> Bool {
        let active = isDictationActive()
        switch HotkeyEventOrigin.verdict(
            kind: kind, keyCode: keyCode, isRepeat: isRepeat, sourcePID: sourcePID,
            dictationActive: active)
        {
        case .ignore:
            return false
        case .cancelOnly:
            onGestureEvent?(.escape)
            return false
        case .map:
            break
        }
        let raw: RawKeyEvent
        switch kind {
        case .flagsChanged: raw = .flagsChanged(keyCode: keyCode, flags: flags, time: time)
        case .keyDown: raw = .keyDown(keyCode: keyCode, isRepeat: isRepeat, time: time)
        case .keyUp: raw = .keyUp(keyCode: keyCode, time: time)
        }
        let mapping = mapper.map(raw, dictationActive: active)
        for gesture in mapping.events { onGestureEvent?(gesture) }
        return mapping.swallow
    }
}
