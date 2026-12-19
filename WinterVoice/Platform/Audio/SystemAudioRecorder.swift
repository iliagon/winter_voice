@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Thread-safe live input level, written from the audio tap thread and read
/// by the recording panel for its waveform visualization.
final class AudioLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0

    func update(_ newValue: Float) {
        lock.lock()
        // Fast attack, slower release: peaks land instantly so speech reads
        // as movement, while the falloff keeps the waveform from flickering.
        value = newValue > value ? newValue : value * 0.72 + newValue * 0.28
        lock.unlock()
    }

    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func reset() {
        lock.lock()
        value = 0
        lock.unlock()
    }
}

@MainActor
final class SystemAudioRecorder: AudioRecording {
    let levelMeter = AudioLevelMeter()
    private let engine = AVAudioEngine()
    private let storage = SampleStorage()
    private let preferences: MicrophonePreferences?
    private var tapInstalled = false
    private var isCapturing = false
    private var activeCaptureDeviceID: AudioDeviceID?
    /// Written once in init and read once in deinit, never concurrently.
    private nonisolated(unsafe) var configurationChangeObserver: NSObjectProtocol?
    private var liveAudioSink: LiveAudioSink?
    /// The current session's live 48 kHz stream; survives a mid-recording
    /// device switch so chunks stay contiguous.
    private var liveChunker: LivePCM16Chunker?
    let supportsLiveAudio = true

    init(preferences: MicrophonePreferences? = nil) {
        self.preferences = preferences
        // Fires when the pinned device vanishes mid-recording (mic unplugged):
        // re-resolve — which lands on the backup mic — and keep capturing.
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor in self?.handleConfigurationChange() }
        }
    }

    deinit {
        if let configurationChangeObserver {
            NotificationCenter.default.removeObserver(configurationChangeObserver)
        }
    }

    func setLiveAudioSink(_ sink: LiveAudioSink?) {
        liveAudioSink = sink
    }

    func start() throws {
        cancel()
        storage.reset()
        levelMeter.reset()
        liveChunker = liveAudioSink.map { LivePCM16Chunker(sink: $0) }
        try configureAndStartEngine()
        isCapturing = true
    }

    private func configureAndStartEngine() throws {
        // AVAudioEngine reports misuse and hardware races (a tap whose format
        // no longer matches the device after a mic switch, an input node with
        // no device) by raising NSException, which Swift cannot catch. Raised
        // inside this async session it corrupts the concurrency runtime and
        // the app crashes moments later in an unrelated main-actor check, so
        // every raising call goes through ObjCExceptionCatcher.
        var input: AVAudioInputNode?
        var sourceFormat: AVAudioFormat?
        do {
            try ObjCExceptionCatcher.run {
                let node = self.engine.inputNode
                self.pinCaptureDevice(on: node)
                input = node
                sourceFormat = node.outputFormat(forBus: 0)
            }
        } catch {
            throw Self.microphoneStartFailure(error)
        }
        guard let input, let sourceFormat,
              sourceFormat.sampleRate > 0, sourceFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
              ),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw DictationFailure(message: "No microphone input is available.", recovery: "Connect or select a microphone and try again.")
        }
        let live = try liveChunker.map { chunker -> LiveConversion in
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(LivePCM16Chunker.sampleRate),
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: sourceFormat, to: format) else {
                throw DictationFailure(message: "No microphone input is available.", recovery: "Connect or select a microphone and try again.")
            }
            return LiveConversion(converter: converter, format: format, chunker: chunker)
        }
        // The tap block runs on AVFoundation's realtime messenger thread.
        // It must be @Sendable with Sendable-only captures: a plain closure
        // formed in this @MainActor method is inferred MainActor-isolated and
        // the Swift 6 runtime traps (EXC_BREAKPOINT) on the audio thread.
        let pipeline = TapConversionPipeline(
            converter: converter,
            targetFormat: targetFormat,
            sourceSampleRate: sourceFormat.sampleRate,
            storage: storage,
            levelMeter: levelMeter,
            gain: preferences?.boost.gain ?? 1,
            live: live
        )
        do {
            try ObjCExceptionCatcher.run {
                input.installTap(onBus: 0, bufferSize: 2_048, format: sourceFormat) { @Sendable buffer, _ in
                    pipeline.process(buffer)
                }
                self.tapInstalled = true
                self.engine.prepare()
            }
            try engine.start()
        } catch {
            // Tear down without touching storage: on a mid-recording restart
            // the samples captured before the disconnect must survive.
            tearDown()
            throw Self.microphoneStartFailure(error)
        }
    }

    private static func microphoneStartFailure(_ error: Error) -> DictationFailure {
        DictationFailure(message: "Could not start the microphone.", recovery: error.localizedDescription)
    }

    /// Points the input AUHAL at the resolved capture device (preferred mic,
    /// else backup, else system default). Without preferences, or if the HAL
    /// refuses, the engine keeps following the system default input.
    private func pinCaptureDevice(on input: AVAudioInputNode) {
        guard let preferences,
              let device = preferences.resolveCaptureDevice(),
              let unit = input.audioUnit else {
            activeCaptureDeviceID = nil
            return
        }
        var deviceID = device.id
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        activeCaptureDeviceID = status == noErr ? device.id : nil
    }

    private func handleConfigurationChange() {
        guard isCapturing else { return }
        // Our own device pinning also raises this notification — ignore it
        // when the engine is still running on the device we just resolved.
        if engine.isRunning,
           let activeCaptureDeviceID,
           preferences?.resolveCaptureDevice()?.id == activeCaptureDeviceID {
            return
        }
        tearDown()
        // Captured samples stay in storage; if the backup mic also fails the
        // user still gets everything recorded up to the disconnect.
        try? configureAndStartEngine()
    }

    func stop() throws -> RecordedAudio {
        isCapturing = false
        tearDown()
        liveChunker?.flush()
        liveChunker = nil
        let samples = storage.snapshot()
        guard !samples.isEmpty else {
            throw DictationFailure(message: "No audio was captured.", recovery: "Hold the configured push-to-talk key and speak before releasing it.")
        }
        return RecordedAudio(samples: samples, sampleRate: 16_000)
    }

    func cancel() {
        isCapturing = false
        tearDown()
        liveChunker = nil
        storage.reset()
        levelMeter.reset()
    }

    private func tearDown() {
        // Teardown runs from failure paths too, where the engine may be half
        // configured; a raise here must not escape into the async session.
        try? ObjCExceptionCatcher.run {
            if self.engine.isRunning { self.engine.stop() }
            if self.tapInstalled {
                self.tapInstalled = false
                self.engine.inputNode.removeTap(onBus: 0)
            }
        }
    }
}

private final class TapConversionPipeline: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private let sourceSampleRate: Double
    private let storage: SampleStorage
    private let levelMeter: AudioLevelMeter
    private let gain: Float
    private let live: LiveConversion?

    init(
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        sourceSampleRate: Double,
        storage: SampleStorage,
        levelMeter: AudioLevelMeter,
        gain: Float,
        live: LiveConversion?
    ) {
        self.live = live
        self.converter = converter
        self.targetFormat = targetFormat
        self.sourceSampleRate = sourceSampleRate
        self.storage = storage
        self.levelMeter = levelMeter
        self.gain = gain
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        live?.process(buffer, gain: gain)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / sourceSampleRate) + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        let supplier = AudioBufferSupplier(buffer: buffer)
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            supplier.take(status: status)
        }
        guard conversionError == nil, let channel = converted.floatChannelData?[0] else { return }
        let count = Int(converted.frameLength)
        if gain != 1 {
            // Mic boost: clamp so an 8× hot signal clips instead of wrapping.
            for index in 0..<count {
                channel[index] = max(-1, min(1, channel[index] * gain))
            }
        }
        storage.append(channel, count: count)
        guard count > 0 else { return }
        var sum: Float = 0
        for index in 0..<count { sum += channel[index] * channel[index] }
        // Perceptual mapping: linear RMS leaves normal speech (~0.01–0.1)
        // near the floor, so the bars barely move. -50…-8 dBFS onto 0…1
        // makes quiet speech visible and loud speech peg the bars.
        let rms = (sum / Float(count)).squareRoot()
        let decibels = 20 * log10(max(rms, .leastNormalMagnitude))
        levelMeter.update(min(1, max(0, (decibels + 50) / 42)))
    }
}

private final class AudioBufferSupplier: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func take(status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer else {
            status.pointee = .noDataNow
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}

private final class SampleStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ pointer: UnsafePointer<Float>, count: Int) {
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        lock.unlock()
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

typealias LiveAudioSink = @Sendable (Data) -> Void

/// Converts tap buffers to 48 kHz mono for the live stream.
private final class LiveConversion: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private let chunker: LivePCM16Chunker

    init(converter: AVAudioConverter, format: AVAudioFormat, chunker: LivePCM16Chunker) {
        self.converter = converter
        self.format = format
        self.chunker = chunker
    }

    func process(_ buffer: AVAudioPCMBuffer, gain: Float) {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        let supplier = AudioBufferSupplier(buffer: buffer)
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            supplier.take(status: status)
        }
        guard conversionError == nil, let channel = converted.floatChannelData?[0] else { return }
        chunker.append(PCM16.encode(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)), gain: gain))
    }
}

enum PCM16 {
    /// Float samples to signed 16-bit little-endian, clamped after gain.
    static func encode(_ samples: UnsafeBufferPointer<Float>, gain: Float = 1) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (index, sample) in samples.enumerated() {
                let value = max(-1, min(1, sample * gain))
                let scaled = value < 0 ? value * 32_768 : value * 32_767
                out[index] = Int16(scaled.rounded()).littleEndian
            }
        }
        return data
    }
}

/// Batches PCM16 bytes into 4096-byte frames (2048 samples, ~43 ms at
/// 48 kHz), the frame size the web client streams. The first frame goes out
/// as soon as any audio exists, like the web worklet, so the server sees
/// speech start without waiting for a full frame.
final class LivePCM16Chunker: @unchecked Sendable {
    static let sampleRate = ChatGPTDictationProtocol.sampleRate
    static let frameBytes = 4_096

    private let lock = NSLock()
    private let sink: LiveAudioSink
    private var pending = Data()
    private var sentAny = false

    init(sink: @escaping LiveAudioSink) { self.sink = sink }

    func append(_ bytes: Data) {
        let frames: [Data] = lock.withLock {
            pending.append(bytes)
            var frames: [Data] = []
            while pending.count >= Self.frameBytes {
                frames.append(pending.prefix(Self.frameBytes))
                pending.removeFirst(Self.frameBytes)
            }
            if !sentAny, frames.isEmpty, !pending.isEmpty {
                frames.append(pending)
                pending.removeAll(keepingCapacity: true)
            }
            if !frames.isEmpty { sentAny = true }
            return frames
        }
        frames.forEach { sink(Data($0)) }
    }

    func flush() {
        let rest: Data = lock.withLock {
            defer { pending.removeAll() }
            return pending
        }
        if !rest.isEmpty { sink(rest) }
    }
}
