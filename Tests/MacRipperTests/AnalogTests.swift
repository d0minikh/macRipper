import Foundation
import AVFoundation
import AudioToolbox
import AppKit
import Testing
@testable import MacRipper

@Suite struct AnalogTests {
    /// Loudness of a side: songs at -18 dBFS, gaps and lead-in at -60 dBFS (surface noise), 100 values per second.
    private func side(_ parts: [(seconds: Double, loud: Bool)]) -> WaveformPeaks {
        var peaks = WaveformPeaks()
        for part in parts {
            let level: Float = part.loud ? 0.125 : 0.001
            let count = Int(part.seconds * WaveformPeaks.bucketsPerSecond)
            peaks.rms += Array(repeating: level, count: count)
            peaks.peak += Array(repeating: level * 2, count: count)
        }
        return peaks
    }

    @Test func detectsSongsBetweenQuietGaps() {
        let peaks = side([(3, false), (0.05, true), (4, false),          // needle drop click in the lead-in
                          (180, true), (2.5, false), (200, true), (0.8, false), (60, true), (3, false), (150, true),
                          (20, false)])
        let tracks = TrackDetector.detect(peaks, settings: TrackDetector.Settings())
        // The 0.8 s pause is shorter than the minimum gap and stays inside the second song.
        #expect(tracks.count == 3)
        #expect(abs(tracks[0].start - 7.05) < 0.5)
        #expect(abs(tracks[0].end - 187.05) < 1.5)
        #expect(abs(tracks[1].start - 189.55) < 1.5)
        #expect(abs(tracks[2].end - (peaks.duration - 20)) < 1.5)
        // Tracks never overlap.
        for (a, b) in zip(tracks, tracks.dropFirst()) { #expect(a.end <= b.start) }
    }

    @Test func clicksInTheGapsDoNotHideThem() {
        var peaks = side([(3, false), (120, true), (3, false), (90, true), (5, false)])
        // A click every 0.15 s, as loud as the music for one 10 ms value.
        for i in stride(from: 0, to: peaks.rms.count, by: 15) { peaks.rms[i] = max(peaks.rms[i], 0.2) }
        let threshold = TrackDetector.suggestedThreshold(peaks.rms)
        var settings = TrackDetector.Settings()
        settings.threshold = threshold
        #expect(TrackDetector.detect(peaks, settings: settings).count == 2)
    }

    @Test func shortPiecesJoinTheirNeighbour() {
        let peaks = side([(2, false), (120, true), (2, false), (8, true), (10, false), (120, true), (5, false)])
        let tracks = TrackDetector.detect(peaks, settings: TrackDetector.Settings())
        #expect(tracks.count == 2)
        // The 8 s piece is closer to the first song and becomes its end.
        #expect(tracks[0].end > 130)
    }

    @Test func thresholdFollowsTheNoiseFloor() {
        let quiet = side([(30, false), (100, true)])
        let threshold = TrackDetector.suggestedThreshold(quiet.rms)
        #expect(threshold > -60 && threshold < -18)
        #expect(TrackDetector.suggestedThreshold([]) == -45)
    }

    /// The recorder used to write the interface format on every start, even an unchanged one; interfaces report that as
    /// a configuration change, and other apps using the interface see it too.
    @Test func interfaceFormatIsOnlyWrittenWhenItDiffers() {
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatLinearPCM
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        format.mSampleRate = 96_000
        format.mBitsPerChannel = 24
        #expect(AudioDevices.isFormat(format, bits: 24, rate: 96_000))
        #expect(!AudioDevices.isFormat(format, bits: 24, rate: 48_000))
        #expect(!AudioDevices.isFormat(format, bits: 16, rate: 96_000))
        #expect(!AudioDevices.isFormat(format, bits: 32, rate: 96_000))
        format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        format.mBitsPerChannel = 32
        #expect(AudioDevices.isFormat(format, bits: 32, rate: 96_000))
    }

    /// The ring between the audio thread and the recorder: channels stay apart, the order survives the wrap-around at
    /// the end of the storage, and audio that does not fit is counted instead of overwriting unread audio.
    @Test func inputRingKeepsAudioInOrder() throws {
        let ring = SampleRing(channels: 2, minimumFrames: 1_000)
        #expect(ring.capacity == 1_024)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        var next: Float = 0, expected: Float = 0
        // 700 frames per slice, read back after each: the third slice wraps around.
        for _ in 0..<5 {
            let left = (0..<700).map { Float($0) + next }, right = left.map { -$0 }
            next += 700
            left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    ring.write(frames: 700) { $0 == 0 ? l.baseAddress! : r.baseAddress! }
                }
            }
            #expect(ring.available == 700)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_024))
            #expect(ring.read(into: buffer) == 700)
            let data = try #require(buffer.floatChannelData)
            for i in 0..<700 {
                #expect(data[0][i] == expected && data[1][i] == -expected)
                expected += 1
            }
        }
        #expect(ring.written == 3_500)
        #expect(ring.dropped == 0)

        // Nobody reads: what does not fit is dropped and counted, what is in the ring stays intact.
        let silence = [Float](repeating: 0.5, count: 700)
        silence.withUnsafeBufferPointer { s in
            ring.write(frames: 700) { _ in s.baseAddress! }
            ring.write(frames: 700) { _ in s.baseAddress! }
        }
        #expect(ring.available == 1_024)
        #expect(ring.dropped == 376)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        #expect(ring.read(into: buffer) == 1_024)
        #expect(ring.available == 0)
        #expect(buffer.floatChannelData![1][1_023] == 0.5)
    }

    @Test func brokenLengthsDoNotCrashTheTimeLabels() {
        #expect(AnalogFormat.time(.infinity) == "0:00")
        #expect(AnalogFormat.time(.nan, tenths: true) == "0:00.0")
        #expect(AnalogFormat.time(3_723.4, tenths: true) == "1:02:03.4")
    }

    @Test func peaksSurviveTheirFile() {
        let peaks = WaveformPeaks(peak: [0.1, 0.9, 0.3], rms: [0.05, 0.4, 0.2])
        #expect(WaveformPeaks(data: peaks.encoded()) == peaks)
        #expect(WaveformPeaks(data: Data("nope".utf8)) == nil)
        #expect(peaks.maxPeak(from: 0, to: 0.02) == 0.9)
        #expect(peaks.maxPeak(from: 0.02, to: 1) == 0.3)
    }

    @Test func tracksAreNumberedAcrossSides() {
        var recording = AnalogRecording(album: "Kind of Blue", albumArtist: "Miles Davis")
        recording.medium = .lp
        var a = AnalogSide(name: "Side A", fileName: "Side A.caf", sampleRate: 96_000, bitDepth: 24, channels: 2)
        a.tracks = [AnalogTrack(start: 1, end: 100, title: "So What"), AnalogTrack(start: 101, end: 200)]
        var b = AnalogSide(name: "Side B", fileName: "Side B.caf", sampleRate: 96_000, bitDepth: 24, channels: 2)
        b.tracks = [AnalogTrack(start: 1, end: 100, title: "All Blues", artist: "Miles Davis Sextet")]
        recording.sides = [a, b]
        let numbers = recording.trackNumbers
        #expect(numbers[b.tracks[0].id] == 3)
        let tags = recording.tags(for: b.tracks[0], number: 3)
        #expect(tags.track == 3 && tags.trackTotal == 3)
        #expect(tags.artist == "Miles Davis Sextet" && tags.albumArtist == "Miles Davis")
        #expect(tags.media == "12\" Vinyl")
        #expect(recording.tags(for: a.tracks[1], number: 2).title == "Track 2")
        #expect(AnalogMedium.cassette.sideName(1) == "Side B")
        #expect(AnalogMedium.reel.sideName(0) == "Part 1")
    }

    @Test func projectFileRoundTrip() throws {
        var recording = AnalogRecording(album: "Test")
        recording.sides = [AnalogSide(name: "Side A", fileName: "Side A.caf", duration: 12, sampleRate: 48_000, bitDepth: 16, channels: 1)]
        recording.export.format = .alac
        let decoded = try JSONDecoder.analog.decode(AnalogRecording.self, from: JSONEncoder.analog.encode(recording))
        #expect(decoded.album == "Test" && decoded.sides.first?.duration == 12 && decoded.export.format == .alac)
    }

    // MARK: Rendering

    /// Three seconds of a 1 kHz tone at -6 dBFS, 48 kHz stereo float, as the recorder writes it.
    private func makeSource(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("Side A.caf")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 2,
                                       AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 144_000)!
        buffer.frameLength = 144_000
        for c in 0..<2 {
            for i in 0..<144_000 { buffer.floatChannelData![c][i] = 0.5 * sin(Float(i) * 2 * .pi * 1000 / 48_000) }
        }
        try file.write(from: buffer)
        return url
    }

    private func fileFormat(_ url: URL) throws -> AudioStreamBasicDescription {
        var ref: ExtAudioFileRef?
        #expect(ExtAudioFileOpenURL(url as CFURL, &ref) == noErr)
        defer { if let ref { ExtAudioFileDispose(ref) } }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ExtAudioFileGetProperty(ref!, kExtAudioFileProperty_FileDataFormat, &size, &format)
        return format
    }

    private func peak(_ url: URL) throws -> (frames: Int64, peak: Float, rate: Double, first: Float) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        var peak: Float = 0
        for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(buffer.floatChannelData![0][i])) }
        return (file.length, peak, file.processingFormat.sampleRate, abs(buffer.floatChannelData![0][0]))
    }

    @Test func rendersSixteenBitFLACWithGainAndFades() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipperTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try makeSource(in: folder)
        let output = folder.appendingPathComponent("track.flac")
        try AnalogExporter.render(source: source, from: 0.5, to: 2.5, gain: 1.8, fadeIn: 0.5, fadeOut: 0,
                                  output: output, format: .flac, sampleRate: 48_000, bitDepth: 16)
        let format = try fileFormat(output)
        #expect(format.mFormatID == kAudioFormatFLAC)
        #expect(format.mFormatFlags == kAppleLosslessFormatFlag_16BitSourceData)
        let result = try peak(output)
        #expect(abs(result.frames - 96_000) < 10)
        #expect(abs(result.peak - 0.9) < 0.02)          // -6 dBFS raised by 1.8
        #expect(result.first < 0.01)                     // the fade starts from silence
    }

    @Test func resamplesAndClampsWhenExportingALAC() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipperTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try makeSource(in: folder)
        let output = folder.appendingPathComponent("track.m4a")
        try AnalogExporter.render(source: source, from: 0, to: 3, gain: 4, fadeIn: 0, fadeOut: 0,
                                  output: output, format: .alac, sampleRate: 44_100, bitDepth: 24)
        let format = try fileFormat(output)
        #expect(format.mFormatID == kAudioFormatAppleLossless)
        #expect(format.mFormatFlags == kAppleLosslessFormatFlag_24BitSourceData)
        let result = try peak(output)
        #expect(result.rate == 44_100)
        #expect(abs(result.frames - 132_300) < 200)
        #expect(result.peak <= 1.0)                      // a gain of 4 would reach 2.0 without clamping
    }

    @Test func exportsTaggedTracksIntoTheMusicFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipperTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try makeSource(in: folder)
        var recording = AnalogRecording(album: "Test Album", albumArtist: "Test Artist", date: "1979")
        recording.folder = folder
        var side = AnalogSide(name: "Side A", fileName: "Side A.caf", duration: 3, sampleRate: 48_000, bitDepth: 24, channels: 2)
        side.tracks = [AnalogTrack(start: 0.1, end: 1.4, title: "First"), AnalogTrack(start: 1.6, end: 2.9, title: "Second")]
        recording.sides = [side]
        recording.export.format = .flac
        recording.export.normalize = false
        var config = AppConfig()
        config.musicPath = folder.appendingPathComponent("Music").path
        config.audioFolderPattern = "{artist}/{album} ({year})"
        config.audioFilePattern = "{track} - {title}"
        let exported = try await AnalogExporter(recording: recording, config: config, runner: ProcessRunner(), log: nil)
            .export { _ in }.folder
        #expect(exported.lastPathComponent == "Test Album (1979)")
        let second = exported.appendingPathComponent("02 - Second.flac")
        let contents = try await TagReader.read(second)
        #expect(contents.tags.title == "Second")
        #expect(contents.tags.track == 2 && contents.tags.trackTotal == 2)
        #expect(contents.tags.albumArtist == "Test Artist")
        #expect(abs(contents.info.duration - 1.3) < 0.05)
        // No partial files are left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: exported.path)
        #expect(names.sorted() == ["01 - First.flac", "02 - Second.flac"])
    }
}

@Suite struct AnalogAuditTests {
    @Test func olderProjectFilesStillLoad() throws {
        // A project file without fields added later (exportedFiles, a new export option, a track's composer).
        let json = """
        {"id":"D5129DA6-C4C8-4CAB-A2DC-E791E232E04C","created":"2026-11-14T08:14:47Z","medium":"lp","album":"Old",
         "export":{"format":"alac"},
         "sides":[{"id":"B7940C5F-3BFF-4384-8BE8-9964E207FC77","name":"Side A","fileName":"Side A.caf","duration":60,
                   "sampleRate":96000,"bitDepth":24,"channels":2,"recorded":"2026-11-14T08:14:47Z",
                   "tracks":[{"id":"C7940C5F-3BFF-4384-8BE8-9964E207FC77","start":1,"end":50,"title":"One"}]}]}
        """
        let recording = try AnalogRecording.decodeLenient(Data(json.utf8))
        #expect(recording.album == "Old" && recording.export.format == .alac && recording.export.normalize)
        #expect(recording.sides.first?.tracks.first?.title == "One")
        #expect(recording.exportedFiles.isEmpty)
    }

    @Test func damagedProjectFilesCannotReachOtherFiles() {
        var recording = AnalogRecording()
        var good = AnalogSide(name: "Side A", fileName: "Side A.caf", duration: 100, sampleRate: 48_000, bitDepth: 24, channels: 2)
        good.tracks = [AnalogTrack(start: 50, end: 120), AnalogTrack(start: 10, end: 60), AnalogTrack(start: .nan, end: 5)]
        recording.sides = [
            good,
            AnalogSide(name: "Evil", fileName: "../../Documents/important.pdf", sampleRate: 48_000, bitDepth: 24, channels: 2),
            AnalogSide(name: "Hidden", fileName: ".Recording.json", sampleRate: 48_000, bitDepth: 24, channels: 2),
            AnalogSide(name: "Broken", fileName: "B.caf", sampleRate: 0, bitDepth: 24, channels: 2),
        ]
        recording.sanitize()
        #expect(recording.sides.map(\.name) == ["Side A"])
        let tracks = recording.sides[0].tracks
        #expect(tracks.count == 2)
        #expect(tracks[0].start == 10 && tracks[0].end == 60)
        #expect(tracks[1].start == 60 && tracks[1].end == 100)       // no overlap, not beyond the side
        #expect(!AnalogExporter.isPlainName("../x.flac") && !AnalogExporter.isPlainName(".hidden") && AnalogExporter.isPlainName("01 - A.flac"))
    }

    @Test func linearDetectionMatchesTheMedian() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let rms = (0..<600).map { _ in Float.random(in: 0...0.2, using: &generator) }
            let threshold: Float = -26
            let fast = TrackDetector.loudness(rms, threshold: threshold)
            let linear = Float(pow(10, Double(threshold) / 20))
            for i in rms.indices {
                let window = rms[max(0, i - 15)...min(rms.count - 1, i + 15)].sorted()
                #expect(fast[i] == (window[window.count / 2] >= linear))
            }
        }
    }

    @Test func vectorAnalysisMatchesAPlainLoop() {
        let frames = 4_800 * 3 + 123
        var left = (0..<frames).map { Float(sin(Double($0) * 0.01)) * 0.5 }
        var right = (0..<frames).map { Float(cos(Double($0) * 0.013)) * 0.3 }
        var analyzer = PeakAnalyzer(sampleRate: 480_000)    // 4800 frames per bucket
        // In two uneven pieces, as buffers arrive.
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                _ = analyzer.add(channels: [UnsafePointer(l.baseAddress!), UnsafePointer(r.baseAddress!)], count: 7_000)
                _ = analyzer.add(channels: [UnsafePointer(l.baseAddress! + 7_000), UnsafePointer(r.baseAddress! + 7_000)],
                                 count: frames - 7_000)
            }
        }
        analyzer.flush()
        #expect(analyzer.peaks.peak.count == 4)
        for bucket in 0..<4 {
            let range = (bucket * 4_800)..<min(frames, (bucket + 1) * 4_800)
            let peak = range.map { max(abs(left[$0]), abs(right[$0])) }.max()!
            let rms = (range.map { pow((left[$0] + right[$0]) / 2, 2) }.reduce(0, +) / Float(range.count)).squareRoot()
            #expect(abs(analyzer.peaks.peak[bucket] - peak) < 1e-6)
            #expect(abs(analyzer.peaks.rms[bucket] - rms) < 1e-4)
        }
    }

    @Test func ditherStaysWithinOneStep() {
        var noise = DitherNoise(seed: 42)
        var sum: Float = 0
        for _ in 0..<100_000 {
            let v = noise.next()
            #expect(abs(v) <= 1.0 / 32768)
            sum += v
        }
        #expect(abs(sum / 100_000) < 1e-6)                  // centred on zero
    }

    @Test func exportKeepsFilesItDidNotWrite() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipperTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // One second of a quiet tone.
        let source = folder.appendingPathComponent("Side A.caf")
        do {
            let file = try AVAudioFile(forWriting: source, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0,
                                                                      AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16],
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            for i in 0..<48_000 { buffer.floatChannelData![0][i] = 0.1 * sin(Float(i) * 0.1) }
            try file.write(from: buffer)
        }
        var recording = AnalogRecording(album: "A", albumArtist: "B")
        recording.folder = folder
        var side = AnalogSide(name: "Side A", fileName: "Side A.caf", duration: 1, sampleRate: 48_000, bitDepth: 16, channels: 1)
        side.tracks = [AnalogTrack(start: 0, end: 0.9, title: "Song")]
        recording.sides = [side]
        recording.export.format = .wav
        var config = AppConfig()
        config.musicPath = folder.appendingPathComponent("Music").path
        config.audioFolderPattern = "{album}"
        config.audioFilePattern = "{title}"
        let album = folder.appendingPathComponent("Music/A")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        let foreign = album.appendingPathComponent("Song.wav")
        try Data("not ours".utf8).write(to: foreign)

        let first = try await AnalogExporter(recording: recording, config: config, runner: ProcessRunner(), log: nil).export { _ in }
        #expect(first.files == ["Song (2).wav"])
        #expect(try Data(contentsOf: foreign) == Data("not ours".utf8))

        // Exporting again replaces its own file, still without touching the other one.
        recording.exportedFolder = first.folder.path
        recording.exportedFiles = first.files
        let second = try await AnalogExporter(recording: recording, config: config, runner: ProcessRunner(), log: nil).export { _ in }
        #expect(second.files == ["Song (2).wav"])
        #expect(try Data(contentsOf: foreign) == Data("not ours".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: album.path).sorted() == ["Song (2).wav", "Song.wav"])
    }
}

@Suite @MainActor struct WaveformDrawingTests {
    /// Brightness of a pixel column in the middle of the detail area.
    private func brightness(_ rep: NSBitmapImageRep, x: Int) -> CGFloat {
        let color = rep.colorAt(x: x * Int(rep.pixelsWide) / 1000, y: Int(rep.pixelsHigh) * 3 / 5)?.usingColorSpace(.sRGB)
        return (color?.redComponent ?? 0) + (color?.greenComponent ?? 0) + (color?.blueComponent ?? 0)
    }

    @Test func drawsTheWaveformOfTracksAndGaps() throws {
        // 100 s: silence, a loud song from 20 s to 60 s, silence.
        var peaks = WaveformPeaks()
        for i in 0..<10_000 {
            let loud = i >= 2_000 && i < 6_000
            peaks.peak.append(loud ? 0.8 : 0)
            peaks.rms.append(loud ? 0.3 : 0)
        }
        let track = AnalogTrack(start: 20, end: 60, title: "Song")
        let view = WaveformNSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 260))
        view.appearance = NSAppearance(named: .darkAqua)
        view.update(.init(peaks: peaks, duration: peaks.duration, tracks: [track], numbers: [track.id: 1],
                          selection: [], playhead: 0, isPlaying: false))
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // The song is drawn as a bright waveform, the silence before and after is not.
        #expect(brightness(rep, x: 400) > brightness(rep, x: 100) + 0.5)
        #expect(brightness(rep, x: 400) > brightness(rep, x: 800) + 0.5)
    }
}
