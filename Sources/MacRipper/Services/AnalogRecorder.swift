import Foundation
import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import Synchronization
import os

/// Levels of the recorded inputs, updated about 20 times a second.
struct InputLevels: Equatable {
    var peak: [Float] = []           // linear, 0…1
    var rms: [Float] = []
    var clipped: [Bool] = []
}

/// Records from an audio interface. The input runs while the recorder page is open, so the levels can be set before
/// recording; samples go to a CAF file only between `beginRecording` and `finishRecording`.
///
/// The interface is opened directly with Core Audio's HAL output unit, input only, set to the chosen device before it
/// starts (Apple's Technical Note TN2091). AVAudioEngine was used before: its input first opened the system's default
/// devices – an aggregate of the default output and the default input, often Bluetooth headphones – and switching it
/// to the chosen interface was seen as a configuration change, so the engine stopped itself right after every start.
/// The recorder page switched between "Input not open" and "Ready" once a second.
///
/// The audio thread only copies the chosen inputs into a lock-free ring. A timer moves them from there to a serial
/// queue every 20 ms; file writing and analysis run on that queue, never on the audio thread.
final class AnalogRecorder: @unchecked Sendable {
    struct Configuration: Equatable {
        var deviceID: AudioDeviceID
        var channels: [Int]          // zero-based inputs of the device, one or two
        var sampleRate: Double
        var bitDepth: Int
        var monitor = false
    }

    enum RecorderError: LocalizedError {
        case noInput, unsupported(String), interrupted
        var errorDescription: String? {
            switch self {
            case .noInput: "The audio interface cannot be opened. Check that it is connected and that MacRipper may use the microphone (System Settings › Privacy & Security › Microphone)."
            case .unsupported(let detail): detail
            case .interrupted: "The audio interface stopped delivering audio (disconnected, or its format was changed in another app)."
            }
        }
    }

    /// Called on the main queue.
    var onLevels: (@MainActor (InputLevels, _ newPeaks: [Float], _ recordedFrames: Int64) -> Void)?
    /// The input stopped on its own: the interface went away, another app changed its sample rate or inputs, or it
    /// delivered no audio for a while. The recorder is halted then; its configuration stays for a restart.
    var onInterrupted: (@MainActor () -> Void)?
    var onWriteFailed: (@MainActor (Error) -> Void)?

    static let log = Logger(subsystem: "de.macripper.macRipper", category: "Recorder")

    // Main thread.
    private var input: HALInput?
    private var monitor: MonitorOutput?
    private var deviceObserver: AudioDevices.PropertyObserver?
    private var openedRate: Double?
    private var openedChannels = 0
    private var processingFormat: AVAudioFormat?
    private var monitorRestarts: [Date] = []
    /// Counts the inputs opened, so a late report about one that was replaced meanwhile is ignored.
    private var generation = 0
    private(set) var configuration: Configuration?

    private let queue = DispatchQueue(label: "MacRipper.AnalogRecorder", qos: .userInitiated)
    private let drainQueue = DispatchQueue(label: "MacRipper.AnalogRecorder.drain", qos: .userInteractive)

    // Only touched on `drainQueue`.
    private var drainTimer: DispatchSourceTimer?
    private var ring: SampleRing?
    private var ringFormat: AVAudioFormat?
    private var ringGeneration = 0
    private var monitorPlayer: AVAudioPlayerNode?
    private var monitorQueued = 0
    private var lastWritten = 0
    private var lastProgress: UInt64 = 0
    private var stallReported = false
    private var droppedReported = 0

    // Only touched on `queue`.
    private var file: AVAudioFile?
    private var paused = false
    private var dither = false
    private var noise = DitherNoise()
    private var ditherBuffer: AVAudioPCMBuffer?
    private var frames: Int64 = 0
    private var analyzer = PeakAnalyzer(sampleRate: 48_000)
    private var levels = InputLevels()
    private var lastLevelUpdate: UInt64 = 0
    private var pendingPeaks: [Float] = []
    private var writeError: Error?

    /// The input does not deliver audio for this long: it is treated as stopped.
    private static let stallTimeout: UInt64 = 3_000_000_000
    /// Buffers handed to the monitor and not played yet; more means its output runs slower than the interface.
    private static let monitorBacklog = 12

    var isRunning: Bool { input != nil }

    // MARK: Input

    /// Opens the interface with the configuration and starts metering. With `applyFormat`, sample rate and bit depth
    /// are set on the interface itself, so the converters run at the chosen resolution; without it, the input opens at
    /// whatever format the interface runs at (after another app changed it, say). With `keepingRecording`, a running
    /// recording continues into the same file; this fails if the interface now delivers another format.
    func start(_ config: Configuration, keepingRecording: Bool = false, applyFormat: Bool = true) throws {
        let previous = configuration
        stop()
        if applyFormat {
            _ = AudioDevices.setSampleRate(config.sampleRate, of: config.deviceID)
            AudioDevices.setBitDepth(config.bitDepth, rate: config.sampleRate, of: config.deviceID)
        }

        let input = try HALInput.open(config.deviceID, channels: config.channels)
        if keepingRecording, let previous, previous.sampleRate != input.sampleRate || previous.channels != config.channels {
            throw RecorderError.interrupted
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate,
                                         channels: AVAudioChannelCount(config.channels.count), interleaved: false)
        else { throw RecorderError.unsupported("This input format is not supported.") }
        if !keepingRecording {
            queue.sync {
                analyzer = PeakAnalyzer(sampleRate: input.sampleRate)
                levels = InputLevels()
            }
        }
        try input.start()

        generation += 1
        let generation = generation
        let ring = input.ring
        drainQueue.sync {
            self.ring = ring
            ringFormat = format
            ringGeneration = generation
            lastWritten = 0
            lastProgress = DispatchTime.now().uptimeNanoseconds
            stallReported = false
            droppedReported = 0
            let timer = DispatchSource.makeTimerSource(queue: drainQueue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
            drainTimer = timer
        }
        self.input = input
        processingFormat = format
        configuration = Configuration(deviceID: config.deviceID, channels: config.channels,
                                      sampleRate: input.sampleRate, bitDepth: config.bitDepth, monitor: config.monitor)
        openedRate = AudioDevices.nominalSampleRate(config.deviceID)
        openedChannels = AudioDevices.inputChannelCount(config.deviceID)
        deviceObserver = AudioDevices.observe(device: config.deviceID) { [weak self] in self?.deviceChanged() }
        monitorRestarts = []
        if config.monitor { startMonitor(format) }
        Self.log.notice("Input open: device \(config.deviceID), \(input.sampleRate, format: .fixed(precision: 0)) Hz, inputs \(config.channels, privacy: .public) of \(input.channelCount)")
    }

    func stop() {
        halt()
        configuration = nil
    }

    /// Closes the input but keeps its configuration, for a restart that continues a recording.
    private func halt() {
        deviceObserver = nil
        guard let input else { return }
        input.close()
        self.input = nil
        // The audio the interface delivered until now still goes to the recording.
        drainQueue.sync {
            drain()
            drainTimer?.cancel()
            drainTimer = nil
            ring = nil
            ringFormat = nil
            monitorPlayer = nil
            monitorQueued = 0
        }
        monitor?.stop()
        monitor = nil
        processingFormat = nil
    }

    /// Something about the interface changed. Many notifications leave it as it was (a value set to what it already
    /// was); the input only restarts when the sample rate or the number of inputs really changed, or the interface is
    /// gone.
    @MainActor private func deviceChanged() {
        guard input != nil, let configuration else { return }
        let id = configuration.deviceID
        let alive = AudioDevices.isAlive(id)
        let rate = AudioDevices.nominalSampleRate(id)
        let channels = AudioDevices.inputChannelCount(id)
        if alive, rate == openedRate, channels == openedChannels { return }
        Self.log.notice("Input changed: alive \(alive), \(rate ?? 0, format: .fixed(precision: 0)) Hz (was \(self.openedRate ?? 0, format: .fixed(precision: 0))), \(channels) inputs (was \(self.openedChannels))")
        halt()
        onInterrupted?()
    }

    @MainActor private func stalled(_ generation: Int) {
        guard generation == self.generation, input != nil else { return }
        Self.log.error("Input delivered no audio for 3 seconds")
        halt()
        onInterrupted?()
    }

    // MARK: Monitor

    private func startMonitor(_ format: AVAudioFormat) {
        do {
            let output = try MonitorOutput(format: format) { [weak self] in self?.monitorChanged() }
            monitor = output
            drainQueue.sync {
                monitorPlayer = output.player
                monitorQueued = 0
            }
        } catch {
            // Listening is a convenience; metering and recording go on without it.
            Self.log.error("Monitor output failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The Mac's output changed (headphones plugged in, another default output): its engine stopped; start a new one.
    @MainActor private func monitorChanged() {
        guard let old = monitor, let format = processingFormat else { return }
        // No buffers for the old player while it stops.
        drainQueue.sync {
            monitorPlayer = nil
            monitorQueued = 0
        }
        old.stop()
        monitor = nil
        let now = Date()
        monitorRestarts = monitorRestarts.filter { now.timeIntervalSince($0) < 30 } + [now]
        guard monitorRestarts.count <= 5 else {
            Self.log.error("Monitor output keeps changing; listening stays off")
            return
        }
        startMonitor(format)
    }

    // MARK: Moving audio off the audio thread (on `drainQueue`)

    /// Hands everything in the ring to the processing queue and the monitor, and notices an input that went silent.
    private func drain() {
        guard let ring, let format = ringFormat else { return }
        while true {
            let available = ring.available
            guard available > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(available, 16_384))),
                  ring.read(into: buffer) > 0 else { break }
            queue.async { self.process(buffer) }
            // The monitor only reads the buffer; processing never changes it, so both can use it at once.
            if let player = monitorPlayer, monitorQueued < Self.monitorBacklog {
                monitorQueued += 1
                player.scheduleBuffer(buffer) { [weak self] in
                    self?.drainQueue.async { if let self, self.monitorQueued > 0 { self.monitorQueued -= 1 } }
                }
            }
        }

        let dropped = ring.dropped
        if dropped > droppedReported {
            Self.log.error("Input ring overflowed; \(dropped - self.droppedReported) frames lost")
            droppedReported = dropped
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let written = ring.written
        if written != lastWritten {
            lastWritten = written
            lastProgress = now
        } else if !stallReported, now - lastProgress > Self.stallTimeout {
            stallReported = true
            let generation = ringGeneration
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.stalled(generation) }
            }
        }
    }

    // MARK: Recording

    /// Starts writing to a new CAF file, which has no size limit and stays readable if the app ends unexpectedly.
    func beginRecording(to url: URL, bitDepth: Int, dither: Bool) throws {
        guard let config = configuration else { throw RecorderError.noInput }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: config.sampleRate,
            AVNumberOfChannelsKey: config.channels.count,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: bitDepth == 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        // Audio from before the button was pressed goes to the meters only.
        drainQueue.sync { drain() }
        queue.sync {
            self.file = file
            self.paused = false
            self.dither = dither && bitDepth == 16
            self.frames = 0
            self.writeError = nil
            self.analyzer.reset()
            self.pendingPeaks = []
        }
    }

    func setPaused(_ paused: Bool) { queue.async { self.paused = paused } }

    /// Closes the file and returns the number of frames and the waveform overview of the recording. Everything the
    /// interface delivered before this call is in the file: the ring is emptied first, and the serial queue finishes
    /// earlier buffers before this one.
    /// A write error (a full disk) comes with what was written before it, which is a usable recording; throwing it
    /// instead lost the frame count, and the recording was then deleted as empty.
    func finishRecording() -> (frames: Int64, peaks: WaveformPeaks, error: Error?) {
        drainQueue.sync { drain() }
        return queue.sync {
            defer {
                file = nil
                ditherBuffer = nil
                pendingPeaks = []
            }
            analyzer.flush()
            let peaks = analyzer.peaks
            analyzer.reset()
            return (frames, peaks, writeError)
        }
    }

    // MARK: Processing (on `queue`)

    private func process(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let data = buffer.floatChannelData else { return }
        let channels = Int(buffer.format.channelCount)
        if levels.peak.count != channels {
            levels = InputLevels(peak: Array(repeating: 0, count: channels), rms: Array(repeating: 0, count: channels),
                                 clipped: Array(repeating: false, count: channels))
        }
        for c in 0..<channels {
            var peak: Float = 0, rms: Float = 0
            vDSP_maxmgv(data[c], 1, &peak, vDSP_Length(count))
            vDSP_rmsqv(data[c], 1, &rms, vDSP_Length(count))
            if peak > levels.peak[c] { levels.peak[c] = peak }
            if rms > levels.rms[c] { levels.rms[c] = rms }
            if peak >= 0.999 { levels.clipped[c] = true }
        }

        if let file, !paused, writeError == nil {
            do {
                try file.write(from: dither ? dithered(buffer) : buffer)
                frames += Int64(count)
                pendingPeaks += analyzer.add(buffer)
            } catch {
                writeError = error
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.onWriteFailed?(error) }
                }
            }
        }

        // About 20 updates a second are enough for meters; more would only redraw the window more often.
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastLevelUpdate >= 50_000_000 {
            lastLevelUpdate = now
            let update = levels, peaks = pendingPeaks, frames = frames
            for c in 0..<channels {
                levels.peak[c] = 0
                levels.rms[c] = 0
                levels.clipped[c] = false
            }
            pendingPeaks.removeAll(keepingCapacity: true)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.onLevels?(update, peaks, frames) }
            }
        }
    }

    /// A copy of the buffer with triangular dither of one 16-bit step, so quiet passages fade into noise instead of
    /// distorting. The copy is reused; the original stays untouched for the monitor.
    private func dithered(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        if ditherBuffer == nil || ditherBuffer!.frameCapacity < buffer.frameLength || ditherBuffer!.format != buffer.format {
            ditherBuffer = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: max(buffer.frameLength, 4096))
        }
        guard let out = ditherBuffer, let source = buffer.floatChannelData, let target = out.floatChannelData else { return buffer }
        out.frameLength = buffer.frameLength
        for c in 0..<Int(buffer.format.channelCount) {
            for i in 0..<Int(buffer.frameLength) { target[c][i] = source[c][i] + noise.next() }
        }
        return out
    }

}

/// Builds the waveform overview while audio streams by: peak and RMS per 10 ms, computed with vDSP.
struct PeakAnalyzer {
    let framesPerBucket: Int
    private var peak: Float = 0
    private var sum: Float = 0
    private var filled = 0
    private var mix: [Float] = []
    private(set) var peaks = WaveformPeaks()

    init(sampleRate: Double) {
        framesPerBucket = max(1, Int(sampleRate / WaveformPeaks.bucketsPerSecond))
    }

    mutating func reset() {
        peak = 0; sum = 0; filled = 0
        peaks = WaveformPeaks()
    }

    /// Adds samples and returns the peaks of the buckets completed by them.
    mutating func add(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData else { return [] }
        return add(channels: (0..<Int(buffer.format.channelCount)).map { UnsafePointer(data[$0]) }, count: Int(buffer.frameLength))
    }

    mutating func add(channels: [UnsafePointer<Float>], count: Int) -> [Float] {
        guard !channels.isEmpty else { return [] }
        var completed: [Float] = []
        if mix.count < framesPerBucket { mix = [Float](repeating: 0, count: framesPerBucket) }
        let scale = 1 / Float(channels.count * channels.count)
        var offset = 0
        while offset < count {
            let n = min(framesPerBucket - filled, count - offset)
            let length = vDSP_Length(n)
            for channel in channels {
                var m: Float = 0
                vDSP_maxmgv(channel + offset, 1, &m, length)
                if m > peak { peak = m }
            }
            // Loudness of the channels mixed together: the square of their mean.
            var squares: Float = 0
            if channels.count == 1 {
                vDSP_svesq(channels[0] + offset, 1, &squares, length)
            } else {
                mix.withUnsafeMutableBufferPointer { m in
                    vDSP_vadd(channels[0] + offset, 1, channels[1] + offset, 1, m.baseAddress!, 1, length)
                    for channel in channels.dropFirst(2) { vDSP_vadd(channel + offset, 1, m.baseAddress!, 1, m.baseAddress!, 1, length) }
                    vDSP_svesq(m.baseAddress!, 1, &squares, length)
                }
                squares *= scale
            }
            sum += squares
            filled += n
            offset += n
            if filled == framesPerBucket {
                completed.append(peak)
                peaks.peak.append(peak)
                peaks.rms.append((sum / Float(filled)).squareRoot())
                peak = 0; sum = 0; filled = 0
            }
        }
        return completed
    }

    mutating func flush() {
        guard filled > 0 else { return }
        peaks.peak.append(peak)
        peaks.rms.append((sum / Float(filled)).squareRoot())
        peak = 0; sum = 0; filled = 0
    }

    /// Reads a whole file, for recordings that were imported instead of recorded.
    static func analyze(_ url: URL) throws -> WaveformPeaks {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        var analyzer = PeakAnalyzer(sampleRate: file.processingFormat.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16) else { return WaveformPeaks() }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            _ = analyzer.add(buffer)
        }
        analyzer.flush()
        return analyzer.peaks
    }
}

// MARK: - Input

/// One audio device, recorded through the HAL output unit with only its input enabled. The unit is set to the device
/// before it is initialized, so it never opens the system's default devices.
private final class HALInput {
    let sampleRate: Double
    /// Inputs of the device.
    let channelCount: Int
    let ring: SampleRing
    private let unit: AudioUnit
    private let context: InputContext
    private var running = false
    private var closed = false

    private init(unit: AudioUnit, sampleRate: Double, channelCount: Int, context: InputContext) {
        self.unit = unit
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.context = context
        ring = context.ring
    }

    deinit { close() }

    /// Sets up the unit for the device and the chosen inputs; `start` begins the audio.
    static func open(_ device: AudioDeviceID, channels: [Int]) throws -> HALInput {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance
        else { throw AnalogRecorder.RecorderError.noInput }
        do {
            var on: UInt32 = 1, off: UInt32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                           &on, UInt32(MemoryLayout<UInt32>.size)))
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                           &off, UInt32(MemoryLayout<UInt32>.size)))
            var id = device
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &id, UInt32(MemoryLayout<AudioDeviceID>.size)))

            // The format the interface delivers; the unit cannot change its sample rate on the input side.
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size))
            let deviceChannels = Int(hardware.mChannelsPerFrame)
            guard hardware.mSampleRate > 0, deviceChannels > 0 else { throw AnalogRecorder.RecorderError.noInput }
            guard let last = channels.max(), last < deviceChannels, channels.allSatisfy({ $0 >= 0 }) else {
                throw AnalogRecorder.RecorderError.unsupported("The interface has only \(deviceChannels) inputs.")
            }
            var client = AudioStreamBasicDescription(
                mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: hardware.mChannelsPerFrame, mBitsPerChannel: 32, mReserved: 0)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                           &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))

            // Room for the largest slice the interface may deliver at once, and two seconds in the ring.
            var bufferFrames = UInt32(0)
            size = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                     &bufferFrames, &size)
            let sliceFrames = max(16_384, 2 * Int(bufferFrames), 2 * AudioDevices.bufferFrameSize(device))
            let ring = SampleRing(channels: channels.count, minimumFrames: Int(hardware.mSampleRate * 2))
            let context = InputContext(unit: unit, deviceChannels: deviceChannels, sliceFrames: sliceFrames,
                                       selected: channels, ring: ring)
            var callback = AURenderCallbackStruct(inputProc: inputCallback,
                                                  inputProcRefCon: Unmanaged.passUnretained(context).toOpaque())
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
            try check(AudioUnitInitialize(unit))
            return HALInput(unit: unit, sampleRate: hardware.mSampleRate, channelCount: deviceChannels, context: context)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    func start() throws {
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw AnalogRecorder.RecorderError.unsupported("The interface could not be started (error \(status)).")
        }
        running = true
    }

    /// Stops the audio and releases the unit. When this returns, the audio thread no longer uses the context.
    func close() {
        guard !closed else { return }
        closed = true
        if running { AudioOutputUnitStop(unit) }
        running = false
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AnalogRecorder.RecorderError.noInput }
    }
}

/// Everything the audio thread needs, allocated before the audio starts.
private final class InputContext {
    let unit: AudioUnit
    let ring: SampleRing
    let deviceChannels: Int
    let sliceFrames: Int
    private let scratch: UnsafeMutablePointer<Float>
    private let buffers: UnsafeMutableAudioBufferListPointer
    private let selected: UnsafeMutablePointer<Int>

    init(unit: AudioUnit, deviceChannels: Int, sliceFrames: Int, selected channels: [Int], ring: SampleRing) {
        self.unit = unit
        self.ring = ring
        self.deviceChannels = deviceChannels
        self.sliceFrames = sliceFrames
        scratch = .allocate(capacity: deviceChannels * sliceFrames)
        scratch.initialize(repeating: 0, count: deviceChannels * sliceFrames)
        buffers = AudioBufferList.allocate(maximumBuffers: deviceChannels)
        for c in 0..<deviceChannels {
            buffers[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: UnsafeMutableRawPointer(scratch + c * sliceFrames))
        }
        selected = .allocate(capacity: channels.count)
        selected.initialize(from: channels, count: channels.count)
    }

    deinit {
        free(buffers.unsafeMutablePointer)
        scratch.deallocate()
        selected.deallocate()
    }

    /// On the audio thread: fetch the slice from the unit and copy the chosen inputs into the ring. No locks, no
    /// allocations.
    func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        let count = Int(frames)
        guard count <= sliceFrames else {
            ring.drop(count)
            return noErr
        }
        let bytes = UInt32(count * MemoryLayout<Float>.size)
        for c in 0..<deviceChannels {
            buffers[c].mDataByteSize = bytes
            buffers[c].mData = UnsafeMutableRawPointer(scratch + c * sliceFrames)
        }
        let status = AudioUnitRender(unit, flags, time, bus, frames, buffers.unsafeMutablePointer)
        guard status == noErr else { return status }
        ring.write(frames: count) { UnsafePointer(scratch + selected[$0] * sliceFrames) }
        return noErr
    }
}

private let inputCallback: AURenderCallback = { refCon, flags, time, bus, frames, _ in
    Unmanaged<InputContext>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, bus, frames)
}

/// Passes audio from the audio thread to the recorder without locks: one writer (the audio thread), one reader (the
/// recorder's timer). Frames that do not fit are dropped and counted, never waited for.
final class SampleRing: @unchecked Sendable {
    let channels: Int
    /// Frames per channel, a power of two.
    let capacity: Int
    private let mask: Int
    private let samples: UnsafeMutablePointer<Float>
    private let writePosition = Atomic<Int>(0)
    private let readPosition = Atomic<Int>(0)
    private let droppedFrames = Atomic<Int>(0)

    init(channels: Int, minimumFrames: Int) {
        self.channels = max(1, channels)
        var size = 1024
        while size < minimumFrames { size <<= 1 }
        capacity = size
        mask = size - 1
        samples = .allocate(capacity: self.channels * size)
        samples.initialize(repeating: 0, count: self.channels * size)
    }

    deinit { samples.deallocate() }

    /// Frames waiting to be read.
    var available: Int { writePosition.load(ordering: .acquiring) - readPosition.load(ordering: .relaxed) }
    /// Frames written since the ring was made.
    var written: Int { writePosition.load(ordering: .relaxed) }
    var dropped: Int { droppedFrames.load(ordering: .relaxed) }

    /// Writer side. `source(channel)` gives the samples of each channel of the ring.
    func write(frames: Int, from source: (Int) -> UnsafePointer<Float>) {
        let start = writePosition.load(ordering: .relaxed)
        let free = capacity - (start - readPosition.load(ordering: .acquiring))
        let count = min(frames, free)
        if count < frames { drop(frames - count) }
        guard count > 0 else { return }
        let offset = start & mask, first = min(count, capacity - offset)
        for c in 0..<channels {
            let target = samples + c * capacity, from = source(c)
            (target + offset).update(from: from, count: first)
            if count > first { target.update(from: from + first, count: count - first) }
        }
        writePosition.store(start + count, ordering: .releasing)
    }

    func drop(_ frames: Int) { droppedFrames.wrappingAdd(frames, ordering: .relaxed) }

    /// Reader side: moves as many frames as are waiting and fit into the buffer, which needs as many channels as the
    /// ring. Returns the number of frames.
    @discardableResult
    func read(into buffer: AVAudioPCMBuffer) -> Int {
        let start = readPosition.load(ordering: .relaxed)
        let count = min(writePosition.load(ordering: .acquiring) - start, Int(buffer.frameCapacity))
        guard count > 0, let data = buffer.floatChannelData, Int(buffer.format.channelCount) == channels else { return 0 }
        let offset = start & mask, first = min(count, capacity - offset)
        for c in 0..<channels {
            let source = samples + c * capacity
            data[c].update(from: source + offset, count: first)
            if count > first { (data[c] + first).update(from: source, count: count - first) }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        readPosition.store(start + count, ordering: .releasing)
        return count
    }
}

// MARK: - Monitor

/// Plays the input through the Mac's output. An engine of its own that never opens an input, so changes of the output
/// (headphones plugged in) never stop the recording.
private final class MonitorOutput {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private var observer: NSObjectProtocol?

    init(format: AVAudioFormat, onChange: @escaping @MainActor () -> Void) throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        player.play()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: .main) { _ in
            MainActor.assumeIsolated { onChange() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        player.stop()
        engine.stop()
    }
}
