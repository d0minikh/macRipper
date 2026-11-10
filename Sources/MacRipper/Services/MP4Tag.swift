import Foundation

/// Reads and writes iTunes metadata (moov/udta/meta/ilst) of M4A files directly. Atoms MacRipper does not manage –
/// lyrics, sort names, gapless info, Picard's and other programs' freeform "----" atoms – stay byte for byte.
/// Freeform names follow MusicBrainz Picard, so M4A files get the same fields as FLAC and MP3.
enum MP4Tag {
    struct Item: Equatable {
        /// Four character code, e.g. "©nam", or "----:mean:name" for freeform atoms.
        let key: String
        let raw: Data                   // the complete item atom
        let dataType: Int
        let payload: Data               // contents of its (first) data atom
    }

    // MARK: Atoms

    struct Atom {
        let type: String
        let start: Int                  // offset of the atom header
        let headerSize: Int
        let end: Int                    // offset after the atom
        var bodyStart: Int { start + headerSize }
    }

    static func fourCC(_ s: String) -> Data { s.data(using: .isoLatin1) ?? Data(s.utf8) }

    static func atoms(_ d: [UInt8], in range: Range<Int>) -> [Atom] {
        var result: [Atom] = []
        var pos = range.lowerBound
        while pos + 8 <= range.upperBound {
            var size = be32(d, pos)
            var header = 8
            if size == 1 {
                guard pos + 16 <= range.upperBound else { break }
                // A damaged 64 bit size must not overflow (a trap) or turn negative.
                let high = be32(d, pos + 8)
                guard high < 1 << 30 else { break }
                size = high << 32 | be32(d, pos + 12)
                header = 16
            } else if size == 0 {
                size = range.upperBound - pos
            }
            // Compared without `pos + size`, which a huge size from a damaged file would overflow.
            guard size >= header, size <= range.upperBound - pos else { break }
            let type = String(data: Data(d[(pos + 4)..<(pos + 8)]), encoding: .isoLatin1) ?? ""
            result.append(Atom(type: type, start: pos, headerSize: header, end: pos + size))
            pos += size
        }
        return result
    }

    static func atom(_ type: String, _ body: Data) -> Data { be32Data(body.count + 8) + fourCC(type) + body }

    // MARK: Reading

    /// The metadata items of a file. Only the moov atom is read, never the audio.
    static func readItems(_ url: URL) throws -> [Item] {
        guard let moov = try readMoov(url) else { return [] }
        let d = [UInt8](moov)
        return ilstRange(d).map { items(d, in: $0) } ?? []
    }

    /// Even with large embedded covers a moov atom has a few megabytes; a bigger one comes from a damaged file.
    static let maxMoovSize: UInt64 = 256 * 1024 * 1024

    private static func readMoov(_ url: URL) throws -> Data? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let moov = try topLevelAtoms(handle).atoms.first(where: { $0.type == "moov" }) else { return nil }
        return try read(moov, from: handle, file: url)
    }

    /// The atoms at the top of a file, read from their headers alone, and the file's length.
    static func topLevelAtoms(_ handle: FileHandle) throws -> (atoms: [Atom], length: UInt64) {
        let length = try handle.seekToEnd()
        var result: [Atom] = []
        var pos: UInt64 = 0
        while pos + 8 <= length {
            try handle.seek(toOffset: pos)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else { break }
            let h = [UInt8](header)
            var size = UInt64(be32(h, 0))
            var headerSize = 8
            if size == 1 {
                guard h.count == 16 else { break }
                size = UInt64(be32(h, 8)) << 32 | UInt64(be32(h, 12))
                headerSize = 16
            }
            if size == 0 { size = length - pos }
            // Sizes beyond the end of the file would overflow `pos` below (a trap) or read past the file.
            guard size >= UInt64(headerSize), size <= length - pos, pos + size <= UInt64(Int.max) else { break }
            let type = String(data: Data(h[4..<8]), encoding: .isoLatin1) ?? ""
            result.append(Atom(type: type, start: Int(pos), headerSize: headerSize, end: Int(pos + size)))
            pos += size
        }
        return (result, length)
    }

    private static func read(_ atom: Atom, from handle: FileHandle, file url: URL) throws -> Data {
        guard UInt64(atom.end - atom.start) <= maxMoovSize else {
            throw RipError.failed("\(url.lastPathComponent) is not a valid M4A file")
        }
        try handle.seek(toOffset: UInt64(atom.start))
        let data = try handle.read(upToCount: atom.end - atom.start) ?? Data()
        guard data.count == atom.end - atom.start else { throw RipError.failed("\(url.lastPathComponent) is not a valid M4A file") }
        return data
    }

    /// Range of the ilst body inside a moov atom (which starts at offset 0 of `d`).
    static func ilstRange(_ d: [UInt8]) -> Range<Int>? {
        guard let moov = atoms(d, in: 0..<d.count).first(where: { $0.type == "moov" }),
              let udta = atoms(d, in: moov.bodyStart..<moov.end).first(where: { $0.type == "udta" }),
              let meta = atoms(d, in: udta.bodyStart..<udta.end).first(where: { $0.type == "meta" }),
              // meta starts with 4 bytes of version and flags; a shorter one would make an invalid range (a trap).
              meta.bodyStart + 4 <= meta.end,
              let ilst = atoms(d, in: (meta.bodyStart + 4)..<meta.end).first(where: { $0.type == "ilst" })
        else { return nil }
        return ilst.bodyStart..<ilst.end
    }

    static func items(_ d: [UInt8], in range: Range<Int>) -> [Item] {
        atoms(d, in: range).map { item in
            var key = item.type
            var dataType = 0
            var payload = Data()
            var mean = "", name = ""
            for child in atoms(d, in: item.bodyStart..<item.end) {
                switch child.type {
                case "mean": mean = String(decoding: d[min(child.bodyStart + 4, child.end)..<child.end], as: UTF8.self)
                case "name": name = String(decoding: d[min(child.bodyStart + 4, child.end)..<child.end], as: UTF8.self)
                case "data" where payload.isEmpty && child.end - child.bodyStart >= 8:
                    dataType = be32(d, child.bodyStart) & 0xFFFFFF
                    payload = Data(d[(child.bodyStart + 8)..<child.end])
                default: break
                }
            }
            if key == "----" { key = "----:\(mean):\(name)" }
            return Item(key: key, raw: Data(d[item.start..<item.end]), dataType: dataType, payload: payload)
        }
    }

    /// iTunes atoms → Vorbis names.
    static let names: [String: String] = [
        "\u{A9}nam": "TITLE", "\u{A9}ART": "ARTIST", "aART": "ALBUMARTIST", "\u{A9}alb": "ALBUM", "\u{A9}day": "DATE",
        "\u{A9}gen": "GENRE", "\u{A9}wrt": "COMPOSER", "\u{A9}cmt": "COMMENT", "soaa": "ALBUMARTISTSORT",
    ]

    /// Picard's freeform names (mean com.apple.iTunes) → Vorbis names.
    static let freeformNames: [String: String] = [
        "LABEL": "LABEL", "CATALOGNUMBER": "CATALOGNUMBER", "BARCODE": "BARCODE", "ISRC": "ISRC", "MEDIA": "MEDIA",
        "ORIGINALDATE": "ORIGINALDATE", "ORIGINALYEAR": "ORIGINALYEAR",
        "MUSICBRAINZ ALBUM ID": "MUSICBRAINZ_ALBUMID", "MUSICBRAINZ RELEASE GROUP ID": "MUSICBRAINZ_RELEASEGROUPID",
        "MUSICBRAINZ ALBUM ARTIST ID": "MUSICBRAINZ_ALBUMARTISTID", "MUSICBRAINZ ARTIST ID": "MUSICBRAINZ_ARTISTID",
        "MUSICBRAINZ TRACK ID": "MUSICBRAINZ_TRACKID", "MUSICBRAINZ RELEASE TRACK ID": "MUSICBRAINZ_RELEASETRACKID",
        "MUSICBRAINZ DISC ID": "MUSICBRAINZ_DISCID", "MUSICBRAINZ ALBUM RELEASE COUNTRY": "RELEASECOUNTRY",
    ]

    /// Applies the items to `tags` and returns the cover.
    static func apply(_ items: [Item], to tags: inout AudioTags) -> Data? {
        var cover: Data?
        var genreFromIndex = ""
        for item in items {
            let p = [UInt8](item.payload)
            switch item.key {
            case "trkn", "disk":
                guard p.count >= 6 else { continue }
                let number = Int(p[2]) << 8 | Int(p[3]), total = Int(p[4]) << 8 | Int(p[5])
                if item.key == "trkn" { tags.track = number; tags.trackTotal = total }
                else { tags.disc = number; tags.discTotal = total }
            case "cpil": tags.compilation = p.last == 1
            case "covr": if cover == nil, !p.isEmpty { cover = item.payload }
            case "gnre":
                // Index into the ID3v1 list, plus one.
                if p.count >= 2 {
                    let index = (Int(p[0]) << 8 | Int(p[1])) - 1
                    if ID3Genres.names.indices.contains(index) { genreFromIndex = ID3Genres.names[index] }
                }
            default:
                let value = String(decoding: p, as: UTF8.self)
                if item.key.hasPrefix("----:") {
                    let name = item.key.split(separator: ":", maxSplits: 2).last.map(String.init) ?? ""
                    if let field = freeformNames[name.uppercased()] { TagReader.apply(field, value, to: &tags) }
                } else if let field = names[item.key] {
                    TagReader.apply(field, value, to: &tags)
                }
            }
        }
        if tags.genre.isEmpty { tags.genre = genreFromIndex }
        return cover
    }

    // MARK: Writing

    static let managedKeys: Set<String> = Set(names.keys).union(["trkn", "disk", "cpil", "gnre"])

    static func isManagedFreeform(_ key: String) -> Bool {
        guard key.hasPrefix("----:") else { return false }
        return freeformNames[(key.split(separator: ":", maxSplits: 2).last.map(String.init) ?? "").uppercased()] != nil
    }

    static func newItems(_ t: AudioTags) -> [Data] {
        var items: [Data] = []
        func data(_ type: Int, _ payload: Data) -> Data { atom("data", be32Data(type) + be32Data(0) + payload) }
        func text(_ key: String, _ value: String) {
            if !value.isEmpty { items.append(atom(key, data(1, Data(value.utf8)))) }
        }
        func freeform(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            items.append(atom("----", atom("mean", Data(count: 4) + Data("com.apple.iTunes".utf8))
                              + atom("name", Data(count: 4) + Data(name.utf8)) + data(1, Data(value.utf8))))
        }
        func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        text("\u{A9}nam", t.title)
        text("\u{A9}ART", t.artist)
        text("aART", t.albumArtist)
        text("\u{A9}alb", t.album)
        text("\u{A9}day", t.date)
        text("\u{A9}gen", t.genre)
        text("\u{A9}wrt", t.composer)
        text("\u{A9}cmt", t.comment)
        text("soaa", t.albumArtistSort)
        if t.track > 0 { items.append(atom("trkn", data(0, Data([0, 0] + be16(t.track) + be16(t.trackTotal) + [0, 0])))) }
        if t.disc > 0 { items.append(atom("disk", data(0, Data([0, 0] + be16(t.disc) + be16(t.discTotal))))) }
        if t.compilation { items.append(atom("cpil", data(21, Data([1])))) }
        freeform("LABEL", t.label)
        freeform("CATALOGNUMBER", t.catalogNumber)
        freeform("BARCODE", t.barcode)
        freeform("ISRC", t.isrc)
        freeform("MEDIA", t.media)
        freeform("ORIGINALDATE", t.originalDate)
        freeform("MusicBrainz Album Release Country", t.country)
        freeform("MusicBrainz Album Id", t.musicBrainzReleaseID)
        freeform("MusicBrainz Release Group Id", t.musicBrainzReleaseGroupID)
        freeform("MusicBrainz Album Artist Id", t.musicBrainzAlbumArtistID)
        freeform("MusicBrainz Artist Id", t.musicBrainzArtistID)
        freeform("MusicBrainz Track Id", t.musicBrainzRecordingID)
        freeform("MusicBrainz Release Track Id", t.musicBrainzReleaseTrackID)
        freeform("MusicBrainz Disc Id", t.musicBrainzDiscID)
        if let cover = t.cover { items.append(atom("covr", data(cover.format == "png" ? 14 : 13, cover.data))) }
        return items
    }

    /// Rewrites the ilst atom of an M4A file. When the moov atom changes size and sits before the audio, the chunk
    /// offsets (stco/co64) are moved by the same amount, so the audio stays where the file says it is.
    static func write(_ tags: AudioTags, to url: URL, preservingOtherTags: Bool, keepExistingCover: Bool) throws {
        // Only the moov atom is read and rebuilt; the audio before and after it is copied from the file in chunks
        // when the file is written, so it never has to fit into memory.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let (top, length) = try topLevelAtoms(handle)
        guard let fileMoov = top.first(where: { $0.type == "moov" }) else {
            throw RipError.failed("\(url.lastPathComponent) is not a valid M4A file")
        }
        if top.contains(where: { $0.type == "moof" }) {
            throw RipError.failed("\(url.lastPathComponent) is a fragmented MP4 file, which MacRipper cannot tag")
        }
        let d = [UInt8](try read(fileMoov, from: handle, file: url))
        // From here on, offsets are relative to the start of moov.
        let moov = Atom(type: "moov", start: 0, headerSize: fileMoov.headerSize, end: d.count)

        let existing = ilstRange(d).map { items(d, in: $0) } ?? []
        var ilstBody = Data()
        for item in existing {
            let keep = item.key == "covr"
                ? keepExistingCover && tags.cover == nil
                : preservingOtherTags && !managedKeys.contains(item.key) && !isManagedFreeform(item.key)
            if keep { ilstBody.append(item.raw) }
        }
        newItems(tags).forEach { ilstBody.append($0) }
        let ilst = atom("ilst", ilstBody)

        // Rebuild meta, udta and moov around the new ilst, keeping all their other children.
        func rebuilt(_ container: Atom, prefix: Int = 0, replacing type: String, with child: Data) -> Data {
            var body = Data(d[container.bodyStart..<(container.bodyStart + prefix)])
            var replaced = false
            for a in atoms(d, in: (container.bodyStart + prefix)..<container.end) {
                if a.type == type, !replaced { body.append(child); replaced = true } else { body.append(contentsOf: d[a.start..<a.end]) }
            }
            if !replaced { body.append(child) }
            return atom(container.type, body)
        }
        let udta = atoms(d, in: moov.bodyStart..<moov.end).first { $0.type == "udta" }
        // A meta atom too short for its version and flags is damaged; it is replaced by a new one.
        let meta = udta.flatMap { u in atoms(d, in: u.bodyStart..<u.end).first { $0.type == "meta" && $0.bodyStart + 4 <= $0.end } }
        let newMeta: Data
        if let meta {
            newMeta = rebuilt(meta, prefix: 4, replacing: "ilst", with: ilst)
        } else {
            // version/flags, then the handler iTunes expects ("mdir", "appl").
            let hdlr = atom("hdlr", Data(count: 8) + fourCC("mdir") + fourCC("appl") + Data(count: 9))
            newMeta = atom("meta", Data(count: 4) + hdlr + ilst)
        }
        let newUdta = udta.map { rebuilt($0, replacing: "meta", with: newMeta) } ?? atom("udta", newMeta)
        var newMoov = [UInt8](rebuilt(moov, replacing: "udta", with: newUdta))

        let delta = newMoov.count - d.count
        if delta != 0, top.contains(where: { $0.type == "mdat" && $0.start > fileMoov.start }) {
            shiftChunkOffsets(&newMoov, by: delta, after: fileMoov.start)
        }
        try FileWriting.replace(url, with: [.original(0..<UInt64(fileMoov.start)), .data(Data(newMoov)),
                                            .original(UInt64(fileMoov.end)..<length)])
    }

    /// Adds `delta` to every chunk offset that points behind `after` (the old position of moov).
    static func shiftChunkOffsets(_ moov: inout [UInt8], by delta: Int, after: Int) {
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
        func walk(_ range: Range<Int>) {
            for a in atoms(moov, in: range) {
                if containers.contains(a.type) {
                    walk(a.bodyStart..<a.end)
                } else if a.type == "stco" || a.type == "co64" {
                    let wide = a.type == "co64"
                    guard a.bodyStart + 8 <= a.end else { continue }
                    // The entry count comes from the file; a damaged one must not run past the atom.
                    let count = min(be32(moov, a.bodyStart + 4), (a.end - a.bodyStart - 8) / (wide ? 8 : 4))
                    var pos = a.bodyStart + 8
                    for _ in 0..<count {
                        if wide {
                            let value = Int(be32(moov, pos)) << 32 | be32(moov, pos + 4)
                            // Wrapping add: an absurd offset in a damaged file must not end the app.
                            if value > after { put64(&moov, pos, value &+ delta) }
                            pos += 8
                        } else {
                            let value = be32(moov, pos)
                            if value > after { put32(&moov, pos, value + delta) }
                            pos += 4
                        }
                    }
                }
            }
        }
        walk(0..<moov.count)
    }

    // MARK: Helpers

    static func be32(_ d: [UInt8], _ i: Int) -> Int {
        Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
    }

    static func be32Data(_ v: Int) -> Data {
        Data([UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)])
    }

    static func put32(_ d: inout [UInt8], _ i: Int, _ v: Int) {
        d[i] = UInt8(v >> 24 & 0xFF); d[i + 1] = UInt8(v >> 16 & 0xFF); d[i + 2] = UInt8(v >> 8 & 0xFF); d[i + 3] = UInt8(v & 0xFF)
    }

    static func put64(_ d: inout [UInt8], _ i: Int, _ v: Int) {
        put32(&d, i, v >> 32)
        put32(&d, i + 4, v & 0xFFFF_FFFF)
    }
}
