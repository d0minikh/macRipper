import Foundation
import AVFoundation
import AudioToolbox
import Accelerate

/// Writes the songs of a recording as separate, tagged files: cut at the track boundaries, normalized, faded,
/// optionally restored with FFmpeg, converted to the chosen sample rate and bit depth, then encoded and tagged.
struct AnalogExporter {
    let recording: AnalogRecording
    let config: AppConfig
    let runner: ProcessRunner
    let log: JobLogger?

    struct Progress {
        var fraction: Double
        var message: String
    }

    /// Exports every track and returns the album folder and the names of the files written. Existing files are only
    /// replaced when the previous export of this recording wrote them; anything else in the folder is kept.
    func export(progress: @escaping @MainActor (Progress) -> Void) async throws -> (folder: URL, files: [String]) {
        let options = recording.export
        let format = options.format
        if (format == .mp3 || options.usesFFmpegFilters), Tools.ffmpeg(config) == nil {
            throw RipError.missingTool(format == .mp3 ? "ffmpeg for MP3 (brew install ffmpeg)"
                                                      : "ffmpeg for click, rumble and hiss filters (brew install ffmpeg)")
        }
        let numbers = recording.trackNumbers
        let tracks = recording.sides.flatMap { side in side.tracks.map { (side, $0) } }
        guard !tracks.isEmpty else { throw RipError.failed("The recording has no tracks. Split it into tracks first.") }

        let gain = try normalizationGain()
        if gain != 1 { log?.write("Normalizing by \(String(format: "%+.1f", 20 * log10(gain))) dB") }

        let albumTags = recording.tags(for: tracks[0].1, number: 1)
        let root = AppConfig.expand(config.musicPath)
        let folder = root.appendingPathComponent(AudioRipper.expand(config.audioFolderPattern, albumTags), isDirectory: true)
        // The pattern is filled with tags; the result must stay inside the music folder.
        let rootPath = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        guard folder.standardizedFileURL.path.hasPrefix(rootPath) else {
            throw RipError.failed("The folder pattern leads outside the music folder.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let cover = recording.cover.flatMap { CoverArt.embeddedData($0, maxPixels: config.audioEmbedCoverMaxPixels) }
        let ours = Self.replaceableFiles(of: recording, in: folder)
        let existing = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { $0.lowercased() })
        var written: [String] = []
        var taken = Set<String>()
        for (index, (side, track)) in tracks.enumerated() {
            try Task.checkCancellation()
            let number = numbers[track.id] ?? index + 1
            var tags = recording.tags(for: track, number: number)
            if let cover { tags.cover = .init(data: cover.data, format: cover.format, width: cover.width, height: cover.height) }
            let base = AudioRipper.expand(config.audioFilePattern, tags)
            var name = "\(base).\(format.fileExtension)"
            var n = 2
            // A name is free when no other track uses it and no file is there that this recording did not write.
            func isFree(_ candidate: String) -> Bool {
                let key = candidate.lowercased()
                return !taken.contains(key) && (!existing.contains(key) || ours.contains(key))
            }
            while !isFree(name) {
                name = "\(base) (\(n)).\(format.fileExtension)"
                n += 1
            }
            taken.insert(name.lowercased())
            await progress(Progress(fraction: Double(index) / Double(tracks.count), message: "Exporting “\(tags.title)”"))
            log?.write("Track \(number): \(tags.title) (\(AnalogFormat.time(track.start, tenths: true))–\(AnalogFormat.time(track.end, tenths: true)) of \(side.name))")
            let output = folder.appendingPathComponent(name)
            try await exportTrack(track, of: side, gain: gain, to: output, temp: temp)
            try await AudioRipper.writeTags(tags, to: output, config: config, runner: runner, log: log)
            written.append(name)
        }
        // Files of the previous export that this one did not write again (renamed or removed tracks) go.
        for old in recording.exportedFiles where Self.isPlainName(old) && ours.contains(old.lowercased())
            && !written.contains(where: { $0.lowercased() == old.lowercased() }) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
        }
        if let cover = recording.cover {
            let base = config.audioCoverFileName.isEmpty ? "cover" : config.audioCoverFileName
            let name = "\(base).\(cover.fileExtension)"
            // A cover that was there before (from a CD rip, say) is kept; only our own is replaced.
            let others = ["jpg", "png"].map { "\(base).\($0)" }.filter { existing.contains($0.lowercased()) && !ours.contains($0.lowercased()) }
            if others.isEmpty {
                for ext in ["jpg", "png"] where ours.contains("\(base).\(ext)".lowercased()) {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(base).\(ext)"))
                }
                if (try? FileManager.default.copyItem(at: cover.url, to: folder.appendingPathComponent(name))) != nil {
                    written.append(name)
                }
            }
        }
        await progress(Progress(fraction: 1, message: "Exported \(tracks.count) tracks"))
        return (folder, written)
    }

    /// Lower-cased names of the files the previous export wrote into this folder.
    static func replaceableFiles(of recording: AnalogRecording, in folder: URL) -> Set<String> {
        guard !recording.exportedFolder.isEmpty,
              URL(fileURLWithPath: recording.exportedFolder).standardizedFileURL == folder.standardizedFileURL else { return [] }
        return Set(recording.exportedFiles.filter(isPlainName).map { $0.lowercased() })
    }

    /// A file name without any path, as stored in the project file.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && name == (name as NSString).lastPathComponent
    }

    /// One gain for the whole recording, so the songs keep their loudness relative to each other.
    func normalizationGain() throws -> Float {
        let options = recording.export
        guard options.normalize else { return 1 }
        var loudest: Float = 0
        for side in recording.sides {
            guard !side.tracks.isEmpty else { continue }
            // Without its overview file the side is read again; skipping it would export it at the wrong level.
            let stored = (try? Data(contentsOf: recording.peaksURL(side))).flatMap { WaveformPeaks(data: $0) }
            let peaks = try stored ?? PeakAnalyzer.analyze(recording.fileURL(side))
            for track in side.tracks { loudest = max(loudest, peaks.maxPeak(from: track.start, to: track.end)) }
        }
        guard loudest > 0.001 else { return 1 }
        let target = Float(pow(10, options.normalizeTarget / 20))
        // Never boost by more than 20 dB: that would only make the noise of a nearly silent recording loud.
        return min(target / loudest, 10)
    }

    private func exportTrack(_ track: AnalogTrack, of side: AnalogSide, gain: Float, to output: URL, temp: URL) async throws {
        let options = recording.export
        var source = recording.fileURL(side)
        var start = track.start, end = track.end
        if options.usesFFmpegFilters, let ffmpeg = Tools.ffmpeg(config) {
            // Restoration first, on the untouched audio with a little extra on both sides so the filters settle.
            let raw = temp.appendingPathComponent("raw.caf"), filtered = temp.appendingPathComponent("filtered.caf")
            let margin = min(0.5, start)
            try Self.render(source: source, from: start - margin, to: end, gain: 1, fadeIn: 0, fadeOut: 0,
                            output: raw, format: .caf32, sampleRate: side.sampleRate, bitDepth: 32)
            try await runner.run(ffmpeg, ["-y", "-hide_banner", "-loglevel", "error", "-i", raw.path,
                                          "-af", options.ffmpegFilters.joined(separator: ","),
                                          "-c:a", "pcm_f32le", filtered.path], log: log)
            source = filtered
            start = margin
            end = margin + track.duration
        }
        let rate = targetRate(side.sampleRate)
        // Written next to the target first: a failed or cancelled export leaves the file of the last one alone.
        let partial = output.deletingLastPathComponent().appendingPathComponent(".\(output.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        switch options.format {
        case .mp3:
            guard let ffmpeg = Tools.ffmpeg(config) else { throw RipError.missingTool("ffmpeg for MP3 (brew install ffmpeg)") }
            let wav = temp.appendingPathComponent("track.wav")
            try Self.render(source: source, from: start, to: end, gain: gain, fadeIn: options.fadeIn, fadeOut: options.fadeOut,
                            output: wav, format: .wav, sampleRate: rate, bitDepth: 24)
            try await runner.run(ffmpeg, ["-y", "-hide_banner", "-loglevel", "error", "-i", wav.path,
                                          "-c:a", "libmp3lame", "-q:a", "0", "-f", "mp3", partial.path], log: log)
        default:
            let kind: OutputKind = switch options.format {
            case .flac: .flac
            case .alac: .alac
            case .aac: .aac(bitrate: config.aacBitrate)
            default: .wav
            }
            try Self.render(source: source, from: start, to: end, gain: gain, fadeIn: options.fadeIn, fadeOut: options.fadeOut,
                            output: partial, format: kind, sampleRate: rate, bitDepth: options.bitDepth)
        }
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: partial, to: output)
    }

    /// AAC and MP3 encoders take at most 48 kHz; everything else keeps the chosen rate.
    private func targetRate(_ recorded: Double) -> Double {
        let chosen = recording.export.sampleRate > 0 ? recording.export.sampleRate : recorded
        guard [.aac, .mp3].contains(recording.export.format), chosen > 48_000 else { return chosen }
        return chosen.truncatingRemainder(dividingBy: 44_100) == 0 ? 44_100 : 48_000
    }

    // MARK: Rendering

    enum OutputKind {
        case flac, alac, aac(bitrate: Int), wav, caf32

        var fileType: AudioFileTypeID {
            switch self {
            case .flac: kAudioFileFLACType
            case .alac, .aac: kAudioFileM4AType
            case .wav: kAudioFileWAVEType
            case .caf32: kAudioFileCAFType
            }
        }
    }

    /// Reads a range of a file, applies gain and fades, converts the sample rate and writes the result. 16-bit
    /// results get triangular dither. Samples are clamped, so normalizing never wraps around. Stops when the task is
    /// cancelled.
    static func render(source: URL, from start: Double, to end: Double, gain: Float, fadeIn: Double, fadeOut: Double,
                       output: URL, format kind: OutputKind, sampleRate: Double, bitDepth: Int) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let inFormat = input.processingFormat
        let channels = Int(inFormat.channelCount)
        let first = AVAudioFramePosition(max(0, start) * inFormat.sampleRate)
        let last = min(input.length, AVAudioFramePosition(end * inFormat.sampleRate))
        guard last > first else { throw RipError.failed("A track is empty.") }
        input.framePosition = first

        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                            channels: inFormat.channelCount, interleaved: false)
        else { throw RipError.failed("Unsupported format") }
        let writer = try EncodedFileWriter(url: output, kind: kind, clientFormat: outFormat, bitDepth: bitDepth)
        var finished = false
        defer { if !finished { writer.close(); try? FileManager.default.removeItem(at: output) } }
        let converter = sampleRate == inFormat.sampleRate ? nil : AVAudioConverter(from: inFormat, to: outFormat)
        converter?.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter?.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering

        let chunk: AVAudioFrameCount = 1 << 15
        let total = last - first
        let fadeInFrames = AVAudioFramePosition(max(0, fadeIn) * inFormat.sampleRate)
        let fadeOutFrames = AVAudioFramePosition(max(0, fadeOut) * inFormat.sampleRate)
        let dither = bitDepth == 16 && kind.isLinearOrLossless
        var noise = DitherNoise()
        var position: AVAudioFramePosition = 0
        // Allocated once; every block reuses them.
        guard let block = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: chunk),
              let ramp = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: chunk) else {
            throw RipError.failed("Out of memory")
        }
        let gains = ramp.floatChannelData![0]

        /// Next block of the source with gain and fades applied, or nil at the end of the range.
        func nextBlock() throws -> AVAudioPCMBuffer? {
            guard position < total else { return nil }
            let count = AVAudioFrameCount(min(AVAudioFramePosition(chunk), total - position))
            try input.read(into: block, frameCount: count)
            let n = Int(block.frameLength)
            guard n > 0, let data = block.floatChannelData else { return nil }
            let inFade = (fadeInFrames > 0 && position < fadeInFrames) || (fadeOutFrames > 0 && total - position - AVAudioFramePosition(n) < fadeOutFrames)
            if inFade {
                // Per-frame gain only for the blocks that contain a fade.
                for i in 0..<n {
                    let frame = position + AVAudioFramePosition(i)
                    var g = gain
                    if fadeInFrames > 0, frame < fadeInFrames { g *= Float(frame) / Float(fadeInFrames) }
                    let remaining = total - frame
                    if fadeOutFrames > 0, remaining < fadeOutFrames { g *= Float(remaining) / Float(fadeOutFrames) }
                    gains[i] = g
                }
                for c in 0..<channels { vDSP_vmul(data[c], 1, gains, 1, data[c], 1, vDSP_Length(n)) }
            } else if gain != 1 {
                var g = gain
                for c in 0..<channels { vDSP_vsmul(data[c], 1, &g, data[c], 1, vDSP_Length(n)) }
            }
            position += AVAudioFramePosition(n)
            return block
        }

        func write(_ buffer: AVAudioPCMBuffer) throws {
            guard let data = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            var low: Float = -1, high: Float = 1
            for c in 0..<channels {
                if dither { for i in 0..<n { data[c][i] += noise.next() } }
                vDSP_vclip(data[c], 1, &low, &high, data[c], 1, vDSP_Length(n))
            }
            try writer.write(buffer)
        }

        if let converter {
            let capacity = AVAudioFrameCount(Double(chunk) * sampleRate / inFormat.sampleRate) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { throw RipError.failed("Out of memory") }
            var readError: Error?
            var done = false
            while !done {
                try Task.checkCancellation()
                out.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: out, error: &conversionError) { _, inputStatus in
                    do {
                        if let block = try nextBlock() {
                            inputStatus.pointee = .haveData
                            return block
                        }
                    } catch {
                        readError = error
                    }
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if let readError { throw readError }
                if let conversionError { throw conversionError }
                // An error without details would otherwise end the track early and silently.
                if status == .error { throw RipError.failed("Converting the sample rate failed.") }
                if out.frameLength > 0 { try write(out) }
                if status == .endOfStream { done = true }
            }
        } else {
            while let block = try nextBlock() {
                try Task.checkCancellation()
                try write(block)
            }
        }
        try writer.finish()
        finished = true
    }
}

extension AnalogExporter.OutputKind {
    var isLinearOrLossless: Bool {
        switch self {
        case .aac, .caf32: false
        default: true
        }
    }
}

/// Encodes float samples into a file with Extended Audio File Services, which, unlike AVAudioFile, can write
/// 16-bit FLAC.
final class EncodedFileWriter {
    private var file: ExtAudioFileRef?

    init(url: URL, kind: AnalogExporter.OutputKind, clientFormat: AVAudioFormat, bitDepth: Int) throws {
        let rate = clientFormat.sampleRate
        let channels = clientFormat.channelCount
        var description = AudioStreamBasicDescription()
        description.mSampleRate = rate
        description.mChannelsPerFrame = channels
        let sourceDepthFlag: UInt32 = bitDepth == 16 ? kAppleLosslessFormatFlag_16BitSourceData
                                                     : kAppleLosslessFormatFlag_24BitSourceData
        switch kind {
        case .flac:
            description.mFormatID = kAudioFormatFLAC
            description.mFormatFlags = sourceDepthFlag
        case .alac:
            description.mFormatID = kAudioFormatAppleLossless
            description.mFormatFlags = sourceDepthFlag
        case .aac:
            description.mFormatID = kAudioFormatMPEG4AAC
            description.mFramesPerPacket = 1024
        case .wav, .caf32:
            let bits = kind.isCAF ? 32 : (bitDepth == 16 ? 16 : 24)
            description.mFormatID = kAudioFormatLinearPCM
            description.mFormatFlags = kind.isCAF ? kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                                                  : kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            description.mBitsPerChannel = UInt32(bits)
            description.mBytesPerFrame = UInt32(bits / 8) * channels
            description.mFramesPerPacket = 1
            description.mBytesPerPacket = description.mBytesPerFrame
        }
        try? FileManager.default.removeItem(at: url)
        var ref: ExtAudioFileRef?
        var status = ExtAudioFileCreateWithURL(url as CFURL, kind.fileType, &description, nil,
                                               AudioFileFlags.eraseFile.rawValue, &ref)
        guard status == noErr, let ref else { throw RipError.failed("Cannot create \(url.lastPathComponent) (error \(status))") }
        file = ref
        var client = clientFormat.streamDescription.pointee
        status = ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat,
                                         UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard status == noErr else { close(); throw RipError.failed("Cannot convert to \(url.lastPathComponent) (error \(status))") }
        if case .aac(let bitrate) = kind {
            var converter: AudioConverterRef?
            var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
            if ExtAudioFileGetProperty(ref, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr, let converter {
                var rate = UInt32(bitrate)
                AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
                var quality = UInt32(kAudioConverterQuality_Max)
                AudioConverterSetProperty(converter, kAudioConverterCodecQuality, UInt32(MemoryLayout<UInt32>.size), &quality)
                // Setting the converter configuration to NULL makes the file pick up the changed converter.
                var none: UnsafeRawPointer?
                ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ConverterConfig,
                                        UInt32(MemoryLayout<UnsafeRawPointer?>.size), &none)
            }
        }
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let file else { return }
        let status = ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList)
        guard status == noErr else { throw RipError.failed("Writing audio failed (error \(status))") }
    }

    /// Closes the file and reports a failure to complete it (a full disk, for example).
    func finish() throws {
        guard let file else { return }
        self.file = nil
        let status = ExtAudioFileDispose(file)
        guard status == noErr else { throw RipError.failed("Finishing the file failed (error \(status))") }
    }

    func close() {
        if let file { ExtAudioFileDispose(file) }
        file = nil
    }

    deinit { close() }
}

private extension AnalogExporter.OutputKind {
    var isCAF: Bool { if case .caf32 = self { true } else { false } }
}
