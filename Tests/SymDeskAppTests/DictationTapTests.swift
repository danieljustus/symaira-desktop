@preconcurrency import AVFoundation
import XCTest

@testable import SymDesk

/// The audio tap block runs on AVAudioEngine's real-time thread. Formed inside a `@MainActor`
/// method, a closure inherits main-actor isolation under Swift 6 and traps there. These tests
/// build the block the way the recorder does (from the main actor, through the nonisolated
/// factory) and run it on background threads with synthetic audio. No microphone, no engine,
/// no permission.
final class DictationTapTests: XCTestCase {
    private func makeFormats() throws -> (input: AVAudioFormat, target: AVAudioFormat, converter: AVAudioConverter) {
        let input = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let target = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: input, to: target))
        return (input, target, converter)
    }

    /// 100 ms of a 440 Hz sine wave at the input rate.
    private func sineBuffer(format: AVAudioFormat, frames: AVAudioFrameCount = 4_800) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            samples[index] = Float(sin(2 * Double.pi * 440 * Double(index) / format.sampleRate)) * 0.5
        }
        return buffer
    }

    @MainActor
    func testTheTapBlockRunsOnABackgroundThreadWithoutTrappingAndAppendsSamples() async throws {
        let formats = try makeFormats()
        let sink = DictationSampleBuffer()
        // Formed here, on the main actor, exactly like `DictationMicRecorder.start()`.
        let block = DictationTapFactory.makeTapBlock(
            sink: sink, converter: formats.converter, targetFormat: formats.target)
        let buffer = try sineBuffer(format: formats.input)
        let time = AVAudioTime(sampleTime: 0, atRate: 48_000)

        let onMain = ThreadFlag()
        let job = TapJob(block: block, buffer: buffer, time: time)
        let done = expectation(description: "tap block ran on a background thread")
        DispatchQueue.global(qos: .userInteractive).async {
            onMain.value = Thread.isMainThread
            for _ in 0..<5 { job.run() }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 10)

        XCTAssertFalse(onMain.value, "the block must run off the main thread")
        let samples = sink.take()
        XCTAssertGreaterThan(samples.count, 3_000, "5 x 100 ms at 16 kHz is about 8000 samples")
        XCTAssertLessThanOrEqual(samples.count, 8_100)
        XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.1, "the signal survived the conversion")
    }

    func testSeveralAudioThreadsAppendWithoutLosingTheBuffer() async throws {
        let formats = try makeFormats()
        let sink = DictationSampleBuffer()
        let buffer = try sineBuffer(format: formats.input)
        // One converter per tap in production; a block per thread here.
        let converters = try (0..<4).map { _ in try XCTUnwrap(AVAudioConverter(from: formats.input, to: formats.target)) }
        let blocks = converters.map {
            DictationTapFactory.makeTapBlock(sink: sink, converter: $0, targetFormat: formats.target)
        }
        let time = AVAudioTime(sampleTime: 0, atRate: 48_000)
        let group = DispatchGroup()
        for block in blocks {
            let job = TapJob(block: block, buffer: buffer, time: time)
            DispatchQueue.global().async(group: group) {
                for _ in 0..<3 { job.run() }
            }
        }
        let finished = expectation(description: "all threads finished")
        group.notify(queue: .global()) { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertGreaterThan(sink.count, 4 * 3 * 1_000)
    }

    func testTheBufferIsCappedAtTenMinutes() throws {
        XCTAssertEqual(dictationMaximumSamples, 16_000 * 600)
        let sink = DictationSampleBuffer()
        sink.reset()
        XCTAssertEqual(sink.count, 0)
        XCTAssertTrue(sink.take().isEmpty)
    }

    /// The recorder must pass the factory's block to `installTap`, never a closure written
    /// inside its `@MainActor` method (which is the trap).
    func testTheRecorderInstallsTheFactoryBlockNotAnInlineClosure() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/SymDeskApp/Dictation/DictationMicRecorder.swift")
        let code = RecordingIsolationTests.stripComments(try String(contentsOf: url, encoding: .utf8))
        let calls = code.components(separatedBy: "installTap(")
        XCTAssertEqual(calls.count - 1, 1, "exactly one installTap call")
        let call = try XCTUnwrap(calls.last).prefix(while: { $0 != ")" })
        XCTAssertTrue(call.contains("block: tapBlock"), String(call))
        XCTAssertFalse(String(call).contains("{"), "no inline closure")
        XCTAssertTrue(code.contains("DictationTapFactory.makeTapBlock("))
        XCTAssertTrue(code.contains("nonisolated static func makeTapBlock("))
    }
}

private final class ThreadFlag: @unchecked Sendable {
    var value = false
}

/// Hands a tap block and its synthetic buffer to another thread, as the engine does.
private final class TapJob: @unchecked Sendable {
    let block: AVAudioNodeTapBlock
    let buffer: AVAudioPCMBuffer
    let time: AVAudioTime

    init(block: @escaping AVAudioNodeTapBlock, buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        self.block = block
        self.buffer = buffer
        self.time = time
    }

    func run() { block(buffer, time) }
}
