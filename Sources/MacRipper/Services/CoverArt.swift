import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One possible album cover from an online source.
struct CoverCandidate: Identifiable, Hashable {
    var id: String { imageURL.absoluteString }
    let source: String
    let imageURL: URL                // full resolution
    let thumbnailURL: URL
    let caption: String
    /// Known size before downloading (Apple Music delivers exactly this), otherwise nil.
    var expectedSize: Int?
}

/// Finds, measures and stores album covers in the best available quality.
enum CoverArt {
    static let appleMusicSize = 3000

    // MARK: Searching

    static func candidates(releaseID: String, releaseGroupID: String, artist: String, album: String,
                           trackCount: Int, includeAppleMusic: Bool) async -> [CoverCandidate] {
        async let release = coverArtArchive(path: releaseID.isEmpty ? nil : "release/\(releaseID)", caption: "This edition")
        async let group = coverArtArchive(path: releaseGroupID.isEmpty ? nil : "release-group/\(releaseGroupID)",
                                          caption: "Any edition of the album")
        async let apple = includeAppleMusic
            ? appleMusic(artist: artist, album: album, trackCount: trackCount) : []
        var seen = Set<URL>()
        return (await release + group + apple).filter { seen.insert($0.imageURL).inserted }
    }

    /// Front covers of a Cover Art Archive release or release group (originals, often scans in full size).
    static func coverArtArchive(path: String?, caption: String) async -> [CoverCandidate] {
        guard let path, let url = URL(string: "https://coverartarchive.org/\(path)"),
              let data = try? await fetch(url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (json["images"] as? [[String: Any]] ?? []).compactMap { image in
            guard image["front"] as? Bool == true || (image["types"] as? [String] ?? []).contains("Front"),
                  let full = (image["image"] as? String).flatMap(httpsURL) else { return nil }
            let thumbs = image["thumbnails"] as? [String: Any] ?? [:]
            let thumb = (thumbs["500"] ?? thumbs["large"] ?? thumbs["250"]) as? String
            return CoverCandidate(source: "Cover Art Archive", imageURL: full,
                                  thumbnailURL: thumb.flatMap(httpsURL) ?? full, caption: caption)
        }
    }

    /// Apple Music artwork is available up to 3000 × 3000 px through the public iTunes Search API.
    static func appleMusic(artist: String, album: String, trackCount: Int) async -> [CoverCandidate] {
        guard !album.isEmpty else { return [] }
        let region = Locale.current.region?.identifier.lowercased() ?? "us"
        async let local = searchAppleMusic("\(artist) \(album)", country: region)
        async let american = region == "us" ? [] : searchAppleMusic("\(artist) \(album)", country: "us")
        let matches = await (local + american).filter { r in
            matches(artist: r["artistName"] as? String ?? "", wanted: artist)
                && matches(album: r["collectionName"] as? String ?? "", wanted: album)
        }
        // Same track count first: most likely the same edition.
        let sorted = matches.sorted { a, b in
            (a["trackCount"] as? Int == trackCount ? 0 : 1) < (b["trackCount"] as? Int == trackCount ? 0 : 1)
        }
        return sorted.compactMap { r in
            guard let art = r["artworkUrl100"] as? String,
                  let full = httpsURL(appleMusicArtwork(art, size: appleMusicSize)),
                  let thumb = httpsURL(appleMusicArtwork(art, size: 600)) else { return nil }
            let name = r["collectionName"] as? String ?? album
            let tracks = r["trackCount"] as? Int
            return CoverCandidate(source: "Apple Music", imageURL: full, thumbnailURL: thumb,
                                  caption: tracks.map { "\(name) · \($0) tracks" } ?? name,
                                  expectedSize: appleMusicSize)
        }
    }

    /// The timeout is short because a rip waits for the cover: a firewall can hold requests back without refusing them.
    private static func searchAppleMusic(_ term: String, country: String) async -> [[String: Any]] {
        var c = URLComponents(string: "https://itunes.apple.com/search")!
        c.queryItems = [URLQueryItem(name: "term", value: term), URLQueryItem(name: "entity", value: "album"),
                        URLQueryItem(name: "limit", value: "25"), URLQueryItem(name: "country", value: country)]
        guard let url = c.url, let data = try? await fetch(url, timeout: 10),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json["results"] as? [[String: Any]] ?? []
    }

    /// `…/100x100bb.jpg` → `…/3000x3000bb.jpg`
    static func appleMusicArtwork(_ url: String, size: Int) -> String {
        url.replacingOccurrences(of: #"/\d+x\d+bb\.(jpg|png)$"#, with: "/\(size)x\(size)bb.jpg", options: .regularExpression)
    }

    static func normalized(_ s: String) -> String {
        var t = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        // Drop edition notes like "(Remastered 2011)" or "[Deluxe Edition]".
        t = t.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?i)\b(deluxe|remaster(ed)?|expanded|edition|version|anniversary)\b"#,
                                   with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "&", with: " and ")
        t = t.replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func matches(artist: String, wanted: String) -> Bool {
        let a = normalized(artist), w = normalized(wanted)
        guard !a.isEmpty, !w.isEmpty else { return false }
        return a == w || a.contains(w) || w.contains(a) || (w == "various artists" && a.contains("various"))
    }

    static func matches(album: String, wanted: String) -> Bool {
        let a = normalized(album), w = normalized(wanted)
        guard !a.isEmpty, !w.isEmpty else { return false }
        return a == w || a.hasPrefix(w + " ") || w.hasPrefix(a + " ")
    }

    // MARK: Downloading and measuring

    struct ImageInfo: Equatable {
        let width: Int
        let height: Int
        let format: String           // jpeg / png
    }

    static func imageInfo(_ data: Data) -> ImageInfo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = props[kCGImagePropertyPixelWidth] as? Int,
              var height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if let orientation = props[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&width, &height) }
        let format = UTType(type)?.conforms(to: .png) == true ? "png" : "jpeg"
        return ImageInfo(width: width, height: height, format: format)
    }

    static func download(_ candidate: CoverCandidate) async throws -> (Data, ImageInfo) {
        let data = try await fetch(candidate.imageURL, timeout: 60)
        guard let info = imageInfo(data) else { throw RipError.failed("The cover from \(candidate.source) is not a valid image") }
        return (data, info)
    }

    /// Picks the sharpest roughly square front cover. Cover Art Archive wins ties because it shows the exact edition.
    static func best(of downloaded: [(CoverCandidate, Data, ImageInfo)]) -> (CoverCandidate, Data, ImageInfo)? {
        downloaded
            .filter { _, _, info in
                let ratio = Double(info.width) / Double(max(info.height, 1))
                return ratio > 0.8 && ratio < 1.25 && min(info.width, info.height) >= 200
            }
            .max { a, b in
                let sa = min(a.2.width, a.2.height), sb = min(b.2.width, b.2.height)
                if sa != sb { return sa < sb }
                return a.0.source != "Cover Art Archive" && b.0.source == "Cover Art Archive"
            }
    }

    /// Automatic choice during identification: the edition's own cover unless another source is clearly sharper.
    static func findBest(releaseID: String, releaseGroupID: String, artist: String, album: String, trackCount: Int,
                         includeAppleMusic: Bool, log: JobLogger?) async -> (CoverCandidate, Data, ImageInfo)? {
        let all = await candidates(releaseID: releaseID, releaseGroupID: releaseGroupID, artist: artist, album: album,
                                   trackCount: trackCount, includeAppleMusic: includeAppleMusic)
        // Edition cover, album cover, and the best Apple Music match are enough to compare.
        var picks: [CoverCandidate] = []
        if let edition = all.first(where: { $0.caption == "This edition" }) { picks.append(edition) }
        if let group = all.first(where: { $0.caption == "Any edition of the album" }) { picks.append(group) }
        if let apple = all.first(where: { $0.source == "Apple Music" }) { picks.append(apple) }
        // Downloaded in parallel: the candidates come from different servers, so this takes as long as the slowest.
        let downloaded = await withTaskGroup(of: (CoverCandidate, Data, ImageInfo)?.self) { group in
            for candidate in picks {
                group.addTask {
                    do {
                        let (data, info) = try await download(candidate)
                        log?.write("Cover candidate: \(candidate.source) (\(candidate.caption)) \(info.width)×\(info.height)")
                        return (candidate, data, info)
                    } catch {
                        log?.write("Cover from \(candidate.source) failed: \(error.localizedDescription)")
                        return nil
                    }
                }
            }
            var results: [(CoverCandidate, Data, ImageInfo)] = []
            for await result in group { if let result { results.append(result) } }
            return results
        }
        return best(of: downloaded)
    }

    // MARK: Storing and embedding

    static var coversFolder: URL {
        let url = AppPaths.support.appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Keeps the original bytes (no recompression) as the job's cover.
    static func store(_ data: Data, info: ImageInfo, source: String, jobID: UUID) throws -> CoverImage {
        let ext = info.format == "png" ? "png" : "jpg"
        let url = coversFolder.appendingPathComponent("\(jobID.uuidString).\(ext)")
        try data.write(to: url, options: .atomic)
        // An older cover in the other format goes last, so a failed write leaves the job its cover.
        try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent("\(jobID.uuidString).\(ext == "png" ? "jpg" : "png")"))
        return CoverImage(path: url.path, width: info.width, height: info.height, bytes: data.count,
                          format: info.format, source: source)
    }

    static let fileExtensions = ["jpg", "png"]

    /// Saves the original cover next to the music files (cover.jpg, folder.png …), replacing an older one of that name.
    /// The old file stays until the new one is complete.
    @discardableResult
    static func saveFile(_ cover: CoverImage, named name: String, in folder: URL) throws -> URL {
        let fm = FileManager.default
        let target = folder.appendingPathComponent("\(name).\(cover.fileExtension)")
        let temp = folder.appendingPathComponent(".macripper-\(UUID().uuidString).\(cover.fileExtension)")
        do {
            try fm.copyItem(at: cover.url, to: temp)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: target)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        for ext in fileExtensions where ext != cover.fileExtension {
            try? fm.removeItem(at: folder.appendingPathComponent("\(name).\(ext)"))
        }
        return target
    }

    /// After an album moved to another folder: removes the cover file macRipper saved in the old one and takes a cover
    /// the user put there along. Nothing happens while other files are left in the old folder, as they belong together.
    static func moveFiles(named name: String, from old: URL, to new: URL, saved: String?) {
        let fm = FileManager.default
        let names = fileExtensions.map { "\(name).\($0)" }
        let items = ((try? fm.contentsOfDirectory(atPath: old.path)) ?? []).filter { $0 != ".DS_Store" }
        guard items.allSatisfy(names.contains) else { return }
        for item in items {
            let source = old.appendingPathComponent(item)
            let present = names.map { new.appendingPathComponent($0).path }.filter(fm.fileExists)
            if item == saved || present.contains(where: { fm.contentsEqual(atPath: $0, andPath: source.path) }) {
                try? fm.removeItem(at: source)
            } else if present.isEmpty {
                try? fm.moveItem(at: source, to: new.appendingPathComponent(item))
            }
        }
    }

    static func importFile(_ file: URL, jobID: UUID) throws -> CoverImage {
        let data = try Data(contentsOf: file)
        guard let info = imageInfo(data) else { throw RipError.failed("\(file.lastPathComponent) is not an image") }
        if info.format == "png" || data.prefix(2) == Data([0xFF, 0xD8]) {
            return try store(data, info: info, source: "File", jobID: jobID)
        }
        // HEIC, TIFF … are converted, because players only understand JPEG and PNG covers.
        guard let jpeg = jpegData(data, maxPixels: max(info.width, info.height)) else {
            throw RipError.failed("\(file.lastPathComponent) could not be converted")
        }
        return try store(jpeg, info: ImageInfo(width: info.width, height: info.height, format: "jpeg"),
                         source: "File", jobID: jobID)
    }

    /// Image to embed into the audio files: the original when it fits, otherwise a high quality downscale.
    /// `maxPixels` 0 means "do not embed".
    static func embeddedData(_ cover: CoverImage, maxPixels: Int) -> (data: Data, format: String, width: Int, height: Int)? {
        guard maxPixels > 0, let data = try? Data(contentsOf: cover.url) else { return nil }
        let largest = max(cover.width, cover.height)
        // Many players and the ID3 standard choke on very large pictures, so 8 MB is the hard limit.
        if largest <= maxPixels, data.count <= 8_000_000 {
            return (data, cover.format, cover.width, cover.height)
        }
        let target = min(maxPixels, largest)
        guard let jpeg = jpegData(data, maxPixels: target), let info = imageInfo(jpeg) else { return nil }
        return (jpeg, "jpeg", info.width, info.height)
    }

    static func jpegData(_ data: Data, maxPixels: Int, quality: Double = 0.92) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: Networking

    /// Image addresses come from the services' answers. Only HTTPS is followed: URLSession would also load
    /// `file:` and other schemes.
    static func httpsURL(_ s: String) -> URL? {
        guard let url = URL(string: s.replacingOccurrences(of: "http://", with: "https://")),
              url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }

    /// Far above any cover (3000 × 3000 px PNGs stay below 30 MB); stops a wrong or hostile address from filling
    /// the memory.
    static let maxImageBytes = 64 * 1024 * 1024

    static func fetch(_ url: URL, timeout: TimeInterval = 20) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else { throw MetadataError.badResponse("not an HTTPS address") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue(Metadata.userAgent, forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MetadataError.badResponse("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard response.expectedContentLength <= Int64(maxImageBytes) else {
            throw MetadataError.badResponse("image too large")
        }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        // The announced length can be missing or wrong, so the received bytes are counted as well.
        var buffer = [UInt8]()
        buffer.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count == 64 * 1024 {
                data.append(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                guard data.count <= maxImageBytes else { throw MetadataError.badResponse("image too large") }
            }
        }
        data.append(contentsOf: buffer)
        return data
    }
}
