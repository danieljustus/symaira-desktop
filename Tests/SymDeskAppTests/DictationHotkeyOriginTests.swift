import CoreGraphics
import SymDictationCore
import XCTest

@testable import SymDesk

/// Only a key press from this Mac's keyboard may start, extend or finish a dictation. A key
/// event that another process posted is ignored; a posted Esc may still cancel.
///
/// What this guards, stated exactly: events posted in the ordinary way carry the sender's
/// process id. A process that holds Accessibility could build an event that looks like
/// hardware (process id 0); not granting Accessibility to agent profiles is the control that
/// holds against that. Remapping tools that act as a virtual HID device (Karabiner-Elements)
/// arrive as hardware events and keep working.
///
/// Nothing here creates an event tap or posts an event: `CGEvent` objects are only built and
/// read.
@MainActor
final class DictationHotkeyOriginTests: XCTestCase {
    private static let sender: Int64 = 4242
    private static let esc = HotkeyEventMapper.escapeKeyCode

    // MARK: - The pure decision

    func testOnlyProcessIdZeroIsHardware() {
        XCTAssertTrue(HotkeyEventOrigin.isHardware(sourcePID: 0))
        for pid: Int64 in [1, 4242, Int64(Int32.max), -1] {
            XCTAssertFalse(HotkeyEventOrigin.isHardware(sourcePID: pid), "\(pid)")
        }
    }

    func testHardwareEventsAlwaysGoToTheMapper() {
        let kinds: [HotkeyEventOrigin.Kind] = [.flagsChanged, .keyDown, .keyUp]
        for kind in kinds {
            for active in [false, true] {
                for code in [UInt16(63), UInt16(61), Self.esc, 0] {
                    XCTAssertEqual(
                        HotkeyEventOrigin.verdict(
                            kind: kind, keyCode: code, isRepeat: false, sourcePID: 0,
                            dictationActive: active),
                        .map, "\(kind) \(code) active=\(active)")
                }
            }
        }
    }

    func testAPostedEventNeverReachesTheMapperAndOnlyEscCancels() {
        let kinds: [HotkeyEventOrigin.Kind] = [.flagsChanged, .keyDown, .keyUp]
        for kind in kinds {
            for active in [false, true] {
                for code in [UInt16(63), UInt16(61), 0, 9] {
                    XCTAssertEqual(
                        HotkeyEventOrigin.verdict(
                            kind: kind, keyCode: code, isRepeat: false, sourcePID: Self.sender,
                            dictationActive: active),
                        .ignore, "\(kind) \(code) active=\(active)")
                }
            }
        }
        // Esc: cancelling is safe, starting never is.
        func esc(
            _ kind: HotkeyEventOrigin.Kind, repeat isRepeat: Bool = false, active: Bool
        ) -> HotkeyEventOrigin.Verdict {
            HotkeyEventOrigin.verdict(
                kind: kind, keyCode: Self.esc, isRepeat: isRepeat, sourcePID: Self.sender,
                dictationActive: active)
        }
        XCTAssertEqual(esc(.keyDown, active: true), .cancelOnly)
        XCTAssertEqual(esc(.keyDown, active: false), .ignore, "nothing to cancel")
        XCTAssertEqual(esc(.keyDown, repeat: true, active: true), .ignore)
        XCTAssertEqual(esc(.keyUp, active: true), .ignore)
        XCTAssertEqual(esc(.flagsChanged, active: true), .ignore)
    }

    // MARK: - Through the monitor, without an event tap

    private struct Harness {
        let monitor: GlobalHotkeyMonitor
        let log: Log
    }

    @MainActor
    private final class Log {
        var events: [DictationGestureEvent] = []
        var active = false
    }

    private func makeMonitor(hotkey: DictationHotkey = .fn) -> Harness {
        let log = Log()
        let monitor = GlobalHotkeyMonitor(hotkey: hotkey)
        monitor.onGestureEvent = { log.events.append($0) }
        monitor.isDictationActive = { log.active }
        return Harness(monitor: monitor, log: log)
    }

    private func press(
        _ h: Harness, hotkey: DictationHotkey = .fn, down: Bool, pid: Int64, time: TimeInterval
    ) {
        _ = h.monitor.process(
            kind: .flagsChanged, keyCode: hotkey.keyCode, flags: down ? hotkey.pressedMask : 0,
            isRepeat: false, sourcePID: pid, time: time)
    }

    func testAPostedFnPressDoesNotStartADictation() {
        let h = makeMonitor()
        press(h, down: true, pid: Self.sender, time: 1)
        press(h, down: false, pid: Self.sender, time: 2)
        XCTAssertEqual(h.log.events, [])
    }

    func testAHardwareFnPressStillStartsAndFinishes() {
        let h = makeMonitor()
        press(h, down: true, pid: 0, time: 1)
        press(h, down: false, pid: 0, time: 2)
        XCTAssertEqual(h.log.events, [.keyDown(at: 1), .keyUp(at: 2)])
    }

    func testAPostedPressDoesNotDisturbTheMapperState() {
        let h = makeMonitor()
        press(h, down: true, pid: Self.sender, time: 1)
        // If the posted press had been taken as "key is down", this real press would be a
        // repeat of the same edge and produce nothing.
        press(h, down: true, pid: 0, time: 2)
        XCTAssertEqual(h.log.events, [.keyDown(at: 2)])
    }

    func testAPostedReleaseDoesNotFinishARecordingTheUserStarted() {
        let h = makeMonitor()
        press(h, down: true, pid: 0, time: 1)
        h.log.active = true
        press(h, down: false, pid: Self.sender, time: 2)
        XCTAssertEqual(h.log.events, [.keyDown(at: 1)], "only the real release finishes it")
        press(h, down: false, pid: 0, time: 3)
        XCTAssertEqual(h.log.events, [.keyDown(at: 1), .keyUp(at: 3)])
    }

    func testAPostedEscCancelsARunningDictationButIsNotSwallowed() {
        let h = makeMonitor()
        h.log.active = true
        let swallowed = h.monitor.process(
            kind: .keyDown, keyCode: Self.esc, flags: 0, isRepeat: false, sourcePID: Self.sender,
            time: 1)
        XCTAssertEqual(h.log.events, [.escape])
        XCTAssertFalse(swallowed, "a posted Esc is left alone for the focused app")
        // The matching key-up is not ours either.
        XCTAssertFalse(
            h.monitor.process(
                kind: .keyUp, keyCode: Self.esc, flags: 0, isRepeat: false, sourcePID: Self.sender,
                time: 2))
        XCTAssertEqual(h.log.events, [.escape])
    }

    func testAPostedEscWithNothingRunningDoesNothing() {
        let h = makeMonitor()
        let swallowed = h.monitor.process(
            kind: .keyDown, keyCode: Self.esc, flags: 0, isRepeat: false, sourcePID: Self.sender,
            time: 1)
        XCTAssertEqual(h.log.events, [])
        XCTAssertFalse(swallowed)
    }

    func testAHardwareEscStillCancelsAndIsSwallowed() {
        let h = makeMonitor()
        h.log.active = true
        let swallowed = h.monitor.process(
            kind: .keyDown, keyCode: Self.esc, flags: 0, isRepeat: false, sourcePID: 0, time: 1)
        XCTAssertEqual(h.log.events, [.escape])
        XCTAssertTrue(swallowed)
    }

    // MARK: - Reading the field from a CGEvent

    func testTheSourceProcessIdIsReadFromTheEvent() throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: Self.sender)
        XCTAssertEqual(GlobalHotkeyMonitor.sourcePID(of: event), Self.sender)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        XCTAssertEqual(GlobalHotkeyMonitor.sourcePID(of: event), 0)
    }

    // MARK: - Source pins

    private static let monitorSource = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/SymDeskApp/Dictation/GlobalHotkeyMonitor.swift")

    func testTheTapCallbackReadsTheSenderAndOnlyAsksTheVerdict() throws {
        let code = RecordingIsolationTests.stripComments(
            try String(contentsOf: Self.monitorSource, encoding: .utf8))
        XCTAssertTrue(code.contains("sourcePID(of: event)"), "the tap reads the event's sender")
        // Every mapped event goes through `process`, which asks the verdict first.
        let process = try XCTUnwrap(code.range(of: "func process("))
        let verdict = try XCTUnwrap(code.range(of: "HotkeyEventOrigin.verdict("))
        let mapping = try XCTUnwrap(code.range(of: "mapper.map("))
        XCTAssertLessThan(process.lowerBound, verdict.lowerBound)
        XCTAssertLessThan(verdict.lowerBound, mapping.lowerBound)
        XCTAssertEqual(code.components(separatedBy: "mapper.map(").count - 1, 1)
    }

    /// The tap's pointer to the monitor must stay valid until the tap is gone.
    func testTheTapOwnsItsMonitorUntilStop() throws {
        let code = RecordingIsolationTests.stripComments(
            try String(contentsOf: Self.monitorSource, encoding: .utf8))
        XCTAssertTrue(code.contains("passRetained(self)"), "the tap retains the monitor")
        XCTAssertFalse(code.contains("passUnretained(self)"), "no unretained pointer to self")
        XCTAssertTrue(code.contains("CFMachPortInvalidate("), "stop() ends the tap's callbacks")
        let stop = try XCTUnwrap(code.range(of: "func stop() {"))
        XCTAssertTrue(code[stop.lowerBound...].contains(".release()"), "stop() balances the retain")
    }
}
