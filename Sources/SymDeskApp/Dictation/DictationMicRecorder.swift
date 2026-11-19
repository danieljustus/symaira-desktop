@preconcurrency import AVFoundation
import Foundation
import SymDictationCore

/// Upper bound so a forgotten hands-free session cannot grow without limit (10 minutes).
let dictationMaximumSamples = 16_000 * 600

enum DictationRecorderError: Error, LocalizedError {
    case microphoneNotAuthorized
    case noInputDevice
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneNotAuthorized:
            "Microphone access is missing. Allow it in System Settings under Privacy & Security."
        case .noInputDevice:
            "No microphone is available."
        case .engineFailed(let reason):
            "Recording could not be started: \(reason)"
        }
    }
}

/// Thread-safe sample accumulator written from the audio thread.
final class DictationSampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func take() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let result = samples
        samples.removeAll(keepingCapacity: false)
        return result
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    /// Converts one tap buffer to the target format and appends it. Called on the audio thread.
    nonisolated func append(
        converting pcm: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
    ) {
        let ratio = format.sampleRate / pcm.format.sampleRate
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        let input = OneShotInput(buffer: pcm)
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            input.next(status: status)
        }
        guard error == nil, let channel = out.floatChannelData?[0], out.frameLength > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let room = dictationMaximumSamples - samples.count
        guard room > 0 else { return }
        samples.append(
            contentsOf: UnsafeBufferPointer(start: channel, count: min(Int(out.frameLength), room)))
    }
}

/// Hands the converter its one input buffer, then reports "no data now". A class so the
/// converter's input block mutates shared state instead of a captured `var`.
private final class OneShotInput: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private var supplied = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if supplied {
            status.pointee = .noDataNow
            return nil
        }
        supplied = true
        status.pointee = .haveData
        return buffer
    }
}

/// Builds the block the audio engine runs on its real-time thread.
///
/// The block is made here, in a `nonisolated` context, and not inside the `@MainActor`
/// recorder: a closure formed in a main-actor method inherits main-actor isolation under
/// Swift 6, and the runtime then traps when AVAudioEngine calls it on the audio queue. It
/// captures only the sample buffer, the converter and the formats, all handed in here.
enum DictationTapFactory {
    nonisolated static func makeTapBlock(
        sink: DictationSampleBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat
    ) -> AVAudioNodeTapBlock {
        let state = TapState(sink: sink, converter: converter, targetFormat: targetFormat)
        return { pcm, _ in state.handle(pcm) }
    }
}

/// What the tap block needs. The converter is not `Sendable`, but only the tap thread uses it
/// after `start()`.
private final class TapState: @unchecked Sendable {
    let sink: DictationSampleBuffer
    let converter: AVAudioConverter
    let targetFormat: AVAudioFormat

    init(sink: DictationSampleBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat) {
        self.sink = sink
        self.converter = converter
        self.targetFormat = targetFormat
    }

    nonisolated func handle(_ pcm: AVAudioPCMBuffer) {
        sink.append(converting: pcm, with: converter, to: targetFormat)
    }
}

/// Records microphone audio into memory while dictation is active.
///
/// The engine exists only between `start()` and `finish()`/`cancel()`, so the microphone is
/// never open outside a held key or a hands-free session. Nothing is written to disk.
@MainActor
final class DictationMicRecorder: DictationRecorder {
    private var engine: AVAudioEngine?
    private let buffer = DictationSampleBuffer()

    func start() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw DictationRecorderError.microphoneNotAuthorized
        }
        cancel()
        buffer.reset()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw DictationRecorderError.noInputDevice
        }
        guard
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw DictationRecorderError.engineFailed("Audio format is not supported")
        }

        let tapBlock = DictationTapFactory.makeTapBlock(
            sink: buffer, converter: converter, targetFormat: targetFormat)
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat, block: tapBlock)
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw DictationRecorderError.engineFailed(error.localizedDescription)
        }
        self.engine = engine
    }

    func finish() -> [Float] {
        stopEngine()
        return buffer.take()
    }

    func cancel() {
        stopEngine()
        buffer.reset()
    }

    private func stopEngine() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}
