import Foundation

/// The kind of record or tape a recording comes from. It sets the MEDIA tag and how the recording is labelled.
enum AnalogMedium: String, Codable, CaseIterable, Identifiable {
    case lp, single, shellac, cassette, reel, other
    var id: String { rawValue }

    var label: String {
        switch self {
        case .lp: "Vinyl LP (33⅓ rpm)"
        case .single: "Vinyl Single (45 rpm)"
        case .shellac: "Shellac (78 rpm)"
        case .cassette: "Cassette"
        case .reel: "Reel-to-Reel Tape"
        case .other: "Other"
        }
    }

    var shortLabel: String {
        switch self {
        case .lp: "LP"
        case .single: "Single"
        case .shellac: "Shellac"
        case .cassette: "Cassette"
        case .reel: "Tape"
        case .other: "Recording"
        }
    }

    /// Media names as MusicBrainz uses them.
    var mediaTag: String {
        switch self {
        case .lp: "12\" Vinyl"
        case .single: "7\" Vinyl"
        case .shellac: "Shellac"
        case .cassette: "Cassette"
        case .reel: "Reel-to-reel"
        case .other: ""
        }
    }

    var symbol: String {
        switch self {
        case .cassette, .reel: "recordingtape"
        default: "record.circle"
        }
    }

    /// What one recording of this medium is called: records and cassettes have two sides.
    func sideName(_ index: Int) -> String {
        switch self {
        case .lp, .single, .shellac, .cassette:
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            return "Side \(index < letters.count ? String(letters[index]) : "\(index + 1)")"
        case .reel, .other:
            return "Part \(index + 1)"
        }
    }
}

/// One song of a recording: a range of a side plus its own tags.
struct AnalogTrack: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double                // seconds into the side
    var end: Double
    var title = ""
    var artist = ""                  // empty = album artist
    var composer = ""
    var artistID = ""
    var recordingID = ""
    var releaseTrackID = ""

    var duration: Double { max(0, end - start) }
}

/// One continuous recording: a side of a record or a tape.
struct AnalogSide: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var fileName: String             // in the recording's folder
    var duration: Double = 0
    var sampleRate: Double
    var bitDepth: Int                // 16, 24 or 32 (32 = floating point)
    var channels: Int
    var recorded = Date()
    var source = ""                  // interface and input it was recorded from
    var tracks: [AnalogTrack] = []

    var formatSummary: String {
        "\(AnalogFormat.rateLabel(sampleRate)) · \(AnalogFormat.bitLabel(bitDepth)) · \(channels == 1 ? "Mono" : "Stereo")"
    }
}

/// How the songs are written when a recording is exported.
struct AnalogExportOptions: Codable, Hashable {
    var format: AudioFormat = .flac
    var bitDepth = 24                // 16 or 24 for lossless and WAV files
    var sampleRate: Double = 0       // 0 = as recorded
    var normalize = true
    var normalizeTarget = -1.0       // dBFS of the loudest peak of the whole recording
    var fadeIn = 0.0                 // seconds
    var fadeOut = 0.0
    var removeClicks = false         // FFmpeg adeclick
    var rumbleFilter = false         // FFmpeg high-pass at 20 Hz
    var reduceHiss = false           // FFmpeg afftdn

    var usesFFmpegFilters: Bool { removeClicks || rumbleFilter || reduceHiss }

    /// FFmpeg filter chain for the restoration options, in the order a restorer would apply them.
    var ffmpegFilters: [String] {
        var filters: [String] = []
        if rumbleFilter { filters.append("highpass=f=20:poles=2") }
        if removeClicks { filters.append("adeclick=window=55:overlap=75") }
        if reduceHiss { filters.append("afftdn=nr=10:nf=-50:tn=1") }
        return filters
    }
}

/// A digitized record or tape: its sides, the songs on them and the album tags.
struct AnalogRecording: Codable, Identifiable, Hashable {
    var id = UUID()
    var created = Date()
    var medium: AnalogMedium = .lp
    var album = ""
    var albumArtist = ""
    var albumArtistSort = ""
    var date = ""
    var genre = ""
    var label = ""
    var catalogNumber = ""
    var barcode = ""
    var country = ""
    var comment = ""
    var compilation = false
    var musicBrainzReleaseID = ""
    var musicBrainzReleaseGroupID = ""
    var musicBrainzAlbumArtistID = ""
    var cover: CoverImage?
    var sides: [AnalogSide] = []
    var export = AnalogExportOptions()
    var exportedFolder = ""
    /// Names of the files the last export wrote; only these may be replaced by the next export.
    var exportedFiles: [String] = []
    var exported: Date?

    /// Folder of the recording; not stored, it is wherever the project file was found.
    var folder = URL(fileURLWithPath: "/")

    enum CodingKeys: String, CodingKey {
        case id, created, medium, album, albumArtist, albumArtistSort, date, genre, label, catalogNumber, barcode,
             country, comment, compilation, musicBrainzReleaseID, musicBrainzReleaseGroupID,
             musicBrainzAlbumArtistID, cover, sides, export, exportedFolder, exportedFiles, exported
    }

    /// Decodes a project file on top of the defaults, so fields added in later versions never make older recordings
    /// unreadable.
    static func decodeLenient(_ data: Data) throws -> AnalogRecording {
        func object<T: Encodable>(_ value: T) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: JSONEncoder.analog.encode(value)) as? [String: Any] ?? [:]
        }
        guard let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RipError.failed("Not a macRipper recording")
        }
        let sideDefaults = try object(AnalogSide(name: "", fileName: "", sampleRate: 48_000, bitDepth: 24, channels: 2))
        let trackDefaults = try object(AnalogTrack(start: 0, end: 0))
        var merged = try object(AnalogRecording()).merging(stored) { $1 }
        merged["export"] = try object(AnalogExportOptions()).merging(stored["export"] as? [String: Any] ?? [:]) { $1 }
        merged["sides"] = (stored["sides"] as? [[String: Any]] ?? []).map { side in
            var result = sideDefaults.merging(side) { $1 }
            result["tracks"] = (side["tracks"] as? [[String: Any]] ?? []).map { trackDefaults.merging($0) { $1 } }
            return result
        }
        return try JSONDecoder.analog.decode(AnalogRecording.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    /// Repairs what a damaged or edited project file could contain: side files must lie in the recording's folder,
    /// and tracks must lie within their side, in order and without overlapping.
    mutating func sanitize() {
        sides.removeAll { side in
            let name = side.fileName
            return name.isEmpty || name.hasPrefix(".") || name.contains("/") || name != (name as NSString).lastPathComponent
                || !(side.sampleRate > 0) || side.channels < 1
        }
        for s in sides.indices {
            let duration = sides[s].duration
            var tracks = sides[s].tracks.filter { $0.start.isFinite && $0.end.isFinite }
            tracks.sort { $0.start < $1.start }
            var last = 0.0
            for t in tracks.indices {
                tracks[t].start = max(tracks[t].start, last, 0)
                if duration > 0 { tracks[t].end = min(tracks[t].end, duration) }
                last = tracks[t].end
            }
            sides[s].tracks = tracks.filter { $0.end - $0.start >= 0.1 }
        }
    }

    /// Takes back the change that turned `before` into `after`. Only what that change touched gets its earlier value, so
    /// undoing an old edit never drops a side recorded since, brings back a deleted one, or loses the export details.
    mutating func revert(from after: AnalogRecording, to before: AnalogRecording) {
        func restore<Value: Equatable>(_ field: WritableKeyPath<AnalogRecording, Value>) {
            if after[keyPath: field] != before[keyPath: field] { self[keyPath: field] = before[keyPath: field] }
        }
        for text in [\.album, \.albumArtist, \.albumArtistSort, \.date, \.genre, \.label, \.catalogNumber, \.barcode,
                     \.country, \.comment, \.musicBrainzReleaseID, \.musicBrainzReleaseGroupID,
                     \.musicBrainzAlbumArtistID] as [WritableKeyPath<AnalogRecording, String>] { restore(text) }
        restore(\.medium)
        restore(\.compilation)
        restore(\.cover)
        restore(\.export)
        for s in sides.indices {
            guard let old = before.sides.first(where: { $0.id == sides[s].id }),
                  let new = after.sides.first(where: { $0.id == sides[s].id }), old.tracks != new.tracks else { continue }
            sides[s].tracks = old.tracks
        }
    }

    var displayTitle: String { album.isEmpty ? "Untitled \(medium.shortLabel)" : album }
    var duration: Double { sides.reduce(0) { $0 + $1.duration } }
    var trackCount: Int { sides.reduce(0) { $0 + $1.tracks.count } }

    func fileURL(_ side: AnalogSide) -> URL { folder.appendingPathComponent(side.fileName) }
    func peaksURL(_ side: AnalogSide) -> URL {
        folder.appendingPathComponent((side.fileName as NSString).deletingPathExtension + ".peaks")
    }

    /// Track number of every track, counted across all sides.
    var trackNumbers: [UUID: Int] {
        var numbers: [UUID: Int] = [:]
        var n = 0
        for side in sides {
            for track in side.tracks {
                n += 1
                numbers[track.id] = n
            }
        }
        return numbers
    }

    /// The tags of one track, as written into its file.
    func tags(for track: AnalogTrack, number: Int) -> AudioTags {
        var tags = AudioTags()
        tags.title = track.title.isEmpty ? "Track \(number)" : track.title
        tags.artist = track.artist.isEmpty ? albumArtist : track.artist
        tags.album = album
        tags.albumArtist = albumArtist
        tags.albumArtistSort = albumArtistSort
        tags.date = date
        tags.track = number
        tags.trackTotal = trackCount
        tags.disc = 1
        tags.discTotal = 1
        tags.genre = genre
        tags.composer = track.composer
        tags.comment = comment
        tags.label = label
        tags.catalogNumber = catalogNumber
        tags.barcode = barcode
        tags.country = country
        tags.media = medium.mediaTag
        tags.compilation = compilation
        tags.musicBrainzReleaseID = musicBrainzReleaseID
        tags.musicBrainzReleaseGroupID = musicBrainzReleaseGroupID
        tags.musicBrainzAlbumArtistID = musicBrainzAlbumArtistID
        tags.musicBrainzArtistID = track.artistID
        tags.musicBrainzRecordingID = track.recordingID
        tags.musicBrainzReleaseTrackID = track.releaseTrackID
        return tags
    }
}

/// Labels and the standard values of sample rates and bit depths.
enum AnalogFormat {
    static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]

    static func rateLabel(_ rate: Double) -> String {
        let khz = rate / 1000
        return khz == khz.rounded() ? "\(Int(khz)) kHz" : "\(khz.formatted(.number.precision(.fractionLength(1)))) kHz"
    }

    static func bitLabel(_ bits: Int) -> String { bits == 32 ? "32-bit float" : "\(bits)-bit" }

    static func bytesPerSecond(rate: Double, bits: Int, channels: Int) -> Double {
        rate * Double(bits / 8) * Double(channels)
    }

    /// "1:02:03" or "2:03", optionally with tenths.
    static func time(_ seconds: Double, tenths: Bool = false) -> String {
        // Int() traps on infinity; a broken length must not end the app.
        let s = seconds.isFinite ? max(0, seconds) : 0
        let whole = Int(s)
        let h = whole / 3600, m = whole / 60 % 60, sec = whole % 60
        var text = h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
        if tenths { text += ".\(Int((s - Double(whole)) * 10))" }
        return text
    }

    static func decibels(_ linear: Float) -> Float { linear > 0 ? 20 * log10(linear) : -160 }
}

/// Peak and loudness overview of a side: one value per 10 ms, enough to draw the waveform at any zoom and to find
/// the gaps between songs without reading the audio again.
struct WaveformPeaks: Equatable {
    static let bucketsPerSecond = 100.0
    var peak: [Float] = []           // largest absolute sample of any channel
    var rms: [Float] = []            // loudness of the channels mixed together

    var duration: Double { Double(peak.count) / Self.bucketsPerSecond }

    /// Largest peak within a time range.
    func maxPeak(from start: Double, to end: Double) -> Float {
        let a = max(0, Int(start * Self.bucketsPerSecond)), b = min(peak.count, Int((end * Self.bucketsPerSecond).rounded(.up)))
        guard a < b else { return 0 }
        return peak[a..<b].max() ?? 0
    }

    // Stored as a small binary file next to the audio: "MRPK", count, then the peaks and the RMS values.
    func encoded() -> Data {
        var data = Data("MRPK".utf8)
        var count = UInt32(peak.count).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        peak.withUnsafeBytes { data.append(contentsOf: $0) }
        rms.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    init(peak: [Float] = [], rms: [Float] = []) {
        self.peak = peak
        self.rms = rms
    }

    init?(data: Data) {
        guard data.count >= 8, data.prefix(4) == Data("MRPK".utf8) else { return nil }
        let count = Int(data[data.startIndex + 4]) | Int(data[data.startIndex + 5]) << 8
            | Int(data[data.startIndex + 6]) << 16 | Int(data[data.startIndex + 7]) << 24
        guard count < 1 << 28, data.count == 8 + count * 8 else { return nil }
        // Copied byte by byte into the arrays: the bytes in `data` need not be aligned for Float.
        func floats(at offset: Int) -> [Float] {
            [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                data.withUnsafeBytes { raw in
                    UnsafeMutableRawBufferPointer(buffer).copyMemory(
                        from: UnsafeRawBufferPointer(rebasing: raw[(8 + offset)..<(8 + offset + count * 4)]))
                }
                initialized = count
            }
        }
        peak = floats(at: 0)
        rms = floats(at: count * 4)
    }
}

/// Finds the songs of a side from its loudness: songs are separated by quiet gaps.
enum TrackDetector {
    struct Settings: Equatable {
        var threshold: Float = -45   // dBFS; quieter counts as a gap
        var minimumGap = 1.5         // seconds
        var minimumTrack = 20.0      // seconds; shorter pieces are joined to a neighbour or dropped at the edges
        var preRoll = 0.3            // seconds kept before a song starts
        var postRoll = 0.8           // seconds kept after it fades out
    }

    /// A threshold a little above the noise floor (surface noise, tape hiss), which works without tuning for most
    /// records and tapes.
    static func suggestedThreshold(_ rms: [Float]) -> Float {
        // The 10th percentile ignores clicks: they are loud, but rare.
        let levels = rms.map(AnalogFormat.decibels).filter { $0 > -120 }.sorted()
        guard !levels.isEmpty else { return -45 }
        let floor = levels[levels.count / 10]
        return min(-25, max(-60, floor + 10))
    }

    /// Whether each moment is louder than the threshold, with clicks and crackle removed: the median of 0.3 s
    /// around each moment must reach it. A click lasts a few milliseconds and disappears; a song or a gap keeps
    /// its level. "The median reaches the threshold" is the same as "at least half of the window reaches it", which a
    /// running count answers without sorting.
    static func loudness(_ rms: [Float], threshold: Float) -> [Bool] {
        let linear = Float(pow(10, Double(threshold) / 20))
        let above = rms.map { $0 >= linear }
        let radius = 15
        var result = [Bool](repeating: false, count: rms.count)
        var count = 0
        var lower = 0, upper = -1
        for i in 0..<rms.count {
            let newLower = max(0, i - radius), newUpper = min(rms.count - 1, i + radius)
            while upper < newUpper { upper += 1; if above[upper] { count += 1 } }
            while lower < newLower { if above[lower] { count -= 1 }; lower += 1 }
            // window[size / 2] of the sorted window reaches the threshold when at least ⌈size / 2⌉ values do.
            let size = upper - lower + 1
            result[i] = count >= (size + 1) / 2
        }
        return result
    }

    static func detect(_ peaks: WaveformPeaks, settings: Settings) -> [(start: Double, end: Double)] {
        let bps = WaveformPeaks.bucketsPerSecond
        let rms = peaks.rms
        guard !rms.isEmpty else { return [] }
        let loud = loudness(rms, threshold: settings.threshold)
        // Sounding stretches, ignoring gaps shorter than the minimum.
        let minGap = Int(settings.minimumGap * bps)
        var segments: [(Int, Int)] = []
        var i = 0
        while i < loud.count {
            guard loud[i] else { i += 1; continue }
            var end = i
            var j = i
            while j < loud.count {
                if loud[j] { end = j; j += 1; continue }
                var k = j
                while k < loud.count, !loud[k] { k += 1 }
                if k - j >= minGap || k == loud.count { break }
                j = k
            }
            segments.append((i, end + 1))
            i = end + 1
            while i < loud.count, !loud[i] { i += 1 }
        }
        // Short pieces: needle drops and clicks at the edges go, short bits inside join their closer neighbour.
        let minTrack = Int(settings.minimumTrack * bps)
        var merged = segments
        var changed = true
        while changed {
            changed = false
            for (index, segment) in merged.enumerated() where segment.1 - segment.0 < minTrack {
                if merged.count == 1 { break }
                if index == 0 || index == merged.count - 1 {
                    // At the edge: drop it unless it sits right next to the neighbouring song.
                    let neighbour = index == 0 ? merged[1] : merged[index - 1]
                    let gap = index == 0 ? neighbour.0 - segment.1 : segment.0 - neighbour.1
                    if gap > minGap * 2 {
                        merged.remove(at: index)
                    } else if index == 0 {
                        merged[1].0 = segment.0
                        merged.remove(at: 0)
                    } else {
                        merged[index - 1].1 = segment.1
                        merged.remove(at: index)
                    }
                } else {
                    let before = segment.0 - merged[index - 1].1
                    let after = merged[index + 1].0 - segment.1
                    if before <= after {
                        merged[index - 1].1 = segment.1
                    } else {
                        merged[index + 1].0 = segment.0
                    }
                    merged.remove(at: index)
                }
                changed = true
                break
            }
        }
        if merged.count == 1, merged[0].1 - merged[0].0 < minTrack / 4 { return [] }
        // Keep a little of the gap before and after each song, but never more than half the gap.
        let total = Double(rms.count) / bps
        return merged.enumerated().map { index, segment in
            var start = Double(segment.0) / bps - settings.preRoll
            var end = Double(segment.1) / bps + settings.postRoll
            if index > 0 { start = max(start, (Double(merged[index - 1].1) / bps + Double(segment.0) / bps) / 2) }
            if index < merged.count - 1 { end = min(end, (Double(segment.1) / bps + Double(merged[index + 1].0) / bps) / 2) }
            return (max(0, start), min(total, end))
        }
    }
}

/// A small, fast random number generator for dither noise: the system generator is far too slow for hundreds of
/// thousands of values per second.
struct DitherNoise {
    private var state: UInt64

    init(seed: UInt64 = UInt64.random(in: 1...UInt64.max)) { state = seed }

    /// Triangular noise of one 16-bit step, added before reducing to 16 bits.
    mutating func next() -> Float {
        (unit() - unit()) * (1.0 / 32768)
    }

    private mutating func unit() -> Float {
        // xorshift64*
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return Float((state &* 2_685_821_657_736_338_717) >> 40) * (1.0 / 16_777_216)
    }
}
