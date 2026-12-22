import AVFoundation
import Foundation
import Network
import SwiftUI
import Testing
@testable import MacRipper

/// Collects values from callbacks that run on other threads.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacRipperTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ToolOutputTests {
    /// Progress is only useful while the tool is running: a line must arrive when it is printed, not once 64 KB are full
    /// or the tool has ended.
    @Test func linesArriveWhileTheToolRuns() async throws {
        let first = Box<Date?>(nil)
        try await ProcessRunner().run("/bin/sh", ["-c", "echo 25; sleep 1.5; echo 100"]) { line in
            if line == "25" { first.change { $0 = Date() } }
        }
        let arrived = try #require(first.value)
        #expect(Date().timeIntervalSince(arrived) > 1)
    }

    @Test func secretsAreMaskedInTheOutput() async throws {
        let secret = "tgram://123456:token/42"
        let lines = Box<[String]>([])
        let output = try await ProcessRunner().run("/bin/echo", ["sent to", secret], redacting: [secret]) { line in
            lines.change { $0.append(line) }
        }
        #expect(!output.contains("token") && output.contains(ProcessRunner.mask))
        #expect(lines.value == ["sent to \(ProcessRunner.mask)"])
        // The error message ends up in the job and in notifications.
        do {
            try await ProcessRunner().run("/bin/sh", ["-c", "echo \"no route to $0\"; exit 3", secret], redacting: [secret])
            Issue.record("The tool should have failed")
        } catch let error as ProcessError {
            #expect(error.status == 3 && !error.tail.contains("token"))
        }
    }

    @Test func linesAreJoinedAcrossChunks() {
        let lines = Box<[String]>([])
        let collector = OutputCollector(onLine: { line in lines.change { $0.append(line) } }, log: nil)
        for part in ["Encod", "ing 1 %\rEncoding 2 %\r\n\nDo", "ne", " ü"] {
            Array(part.utf8).withUnsafeBytes { collector.feed($0) }
        }
        #expect(lines.value == ["Encoding 1 %", "Encoding 2 %"])
        collector.flush()
        #expect(lines.value.last == "Done ü")
    }

    @Test func outputWithoutLineEndsIsLimited() {
        let longest = Box(0)
        let collector = OutputCollector(onLine: { line in longest.change { $0 = max($0, line.count) } }, log: nil)
        let chunk = [UInt8](repeating: 0x61, count: 64 * 1024)
        for _ in 0..<64 { chunk.withUnsafeBytes { collector.feed($0) } }     // 4 MB
        collector.flush()
        #expect(longest.value > 0 && longest.value <= OutputCollector.maxLineBytes + chunk.count)
    }
}

@Suite struct CopyTests {
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Copying a disc once kept every chunk in memory until the end: 25 GB for a Blu-ray.
    @Test func copyingNeedsConstantMemory() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("disc"), target = folder.appendingPathComponent("disc.iso")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        let size: Int64 = 250 << 20
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        // The footprint is that of the whole process, so tests running at the same time can add to it. A copy that keeps
        // its chunks grows by the size of the file every time; one calm attempt proves it does not.
        var growth = UInt64.max
        for _ in 0..<8 where growth >= 100 << 20 {
            growth = min(growth, try await Task.detached { () -> UInt64 in
                let before = Self.footprint()
                var most = before
                var copied: Int64 = 0
                try DataRipper.copyBytes(from: source.path, to: target) {
                    copied = $0
                    most = max(most, Self.footprint())
                }
                #expect(copied == size)
                return most - before
            }.value)
        }
        #expect(growth < 100 << 20)
        #expect(try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int64 == size)
    }

    /// Every chunk arrives in the same buffer, and what is created for one is gone before the next.
    @Test func chunksShareOneBufferAndReleaseTheirObjects() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a")
        try Data(repeating: 7, count: 10_000).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        weak var last: NSObject?
        var addresses = Set<UnsafeRawPointer>()
        var sizes: [Int] = []
        let total = try RawIO.forEachChunk(handle.fileDescriptor, size: 4096, limit: 9_000) { chunk in
            #expect(last == nil)
            let object = NSObject()
            _ = Unmanaged.passRetained(object).autorelease()
            last = object
            addresses.insert(chunk.baseAddress!)
            sizes.append(chunk.count)
            return true
        }
        #expect(total == 9_000 && sizes == [4096, 4096, 808] && addresses.count == 1)
    }

    @Test func copiesEveryByteAndStopsOnRequest() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a"), target = folder.appendingPathComponent("b")
        let data = Data((0..<3_000_001).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try data.write(to: source)
        try DataRipper.copyBytes(from: source.path, to: target) { _ in }
        #expect(try Data(contentsOf: target) == data)
        #expect(throws: CancellationError.self) {
            try DataRipper.copyBytes(from: source.path, to: target) { if $0 > 0 { throw CancellationError() } }
        }
        #expect(throws: RipError.self) {
            try DataRipper.copyBytes(from: folder.appendingPathComponent("missing").path, to: target) { _ in }
        }
    }

    @Test func checksumOfAFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: file)
        #expect(try ToolManager.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

@Suite struct MetadataHardeningTests {
    /// Old iTunes files (ID3v2.2) keep their cover in a PIC frame.
    @Test func readsCoversOfOldTags() throws {
        let image: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]
        let body: [UInt8] = [0] + Array("JPG".utf8) + [3] + Array("Front".utf8) + [0] + image
        let frame = Array("PIC".utf8) + [0, 0, UInt8(body.count)] + body
        let frames = ID3Tag.parse(version: 2, flags: 0, body: frame)
        #expect(frames.map(\.id) == ["APIC"])
        var tags = AudioTags()
        #expect(ID3Tag.apply(frames, to: &tags) == Data(image))
        // A link instead of a picture, and a frame that is cut off.
        #expect(ID3Tag.v24Picture([0] + Array("-->".utf8) + [3, 0, 1, 2]) == nil)
        #expect(ID3Tag.v24Picture([0, 0x4A]) == nil)
    }

    @Test func blurayTitlesAreDecoded() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let meta = folder.appendingPathComponent("BDMV/META/DL")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        try "<x><di:name>Fast &amp; Furious - Blu-ray</di:name></x>"
            .write(to: meta.appendingPathComponent("bdmt_eng.xml"), atomically: true, encoding: .utf8)
        #expect(DiscIdentifier.blurayTitle(mountPoint: folder.path) == "Fast & Furious")
        #expect(DiscIdentifier.decodeEntities("Tom & Jerry") == "Tom & Jerry")
    }

    /// Without a key every shortened query fails the same way; the reason belongs into the log.
    @Test func failedMetadataSearchIsReported() async {
        var config = AppConfig()
        config.metadataProvider = .omdb
        config.omdbAPIKey = ""
        await #expect(throws: MetadataError.self) {
            try await Metadata.identifyVideo(label: "THE_MATRIX_RELOADED", config: config)
        }
    }

    @Test func postersOnlyComeFromTheWeb() async {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await #expect(throws: MetadataError.self) { try await Metadata.downloadImage("file:///etc/hosts", to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}

@Suite struct CoverFileTests {
    private func cover(_ name: String, in folder: URL) throws -> CoverImage {
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return CoverImage(path: url.path, width: 1, height: 1, bytes: 1, format: name.hasSuffix("png") ? "png" : "jpeg", source: "Test")
    }

    @Test func replacesTheCoverAndLeavesNoRest() throws {
        let folder = try temporaryFolder(), album = folder.appendingPathComponent("Album")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try CoverArt.saveFile(try cover("one.jpg", in: folder), named: "cover", in: album)
        try CoverArt.saveFile(try cover("two.jpg", in: folder), named: "cover", in: album)
        #expect(try Data(contentsOf: album.appendingPathComponent("cover.jpg")) == Data("two.jpg".utf8))
        // Another format replaces the old file as well.
        try CoverArt.saveFile(try cover("three.png", in: folder), named: "cover", in: album)
        #expect(try FileManager.default.contentsOfDirectory(atPath: album.path) == ["cover.png"])
        // A missing original leaves the old cover alone.
        let missing = CoverImage(path: "/missing.png", width: 1, height: 1, bytes: 1, format: "png", source: "Test")
        #expect(throws: (any Error).self) { try CoverArt.saveFile(missing, named: "cover", in: album) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: album.path) == ["cover.png"])
    }

    @Test func onlyItsOwnCoverIsRemovedAfterAMove() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fm = FileManager.default
        func makePair(_ name: String) throws -> (old: URL, new: URL) {
            let old = folder.appendingPathComponent("\(name) old"), new = folder.appendingPathComponent("\(name) new")
            for url in [old, new] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
            try Data("cover".utf8).write(to: old.appendingPathComponent("cover.jpg"))
            return (old, new)
        }
        // The user's cover moves along.
        let user = try makePair("user")
        CoverArt.moveFiles(named: "cover", from: user.old, to: user.new, saved: nil)
        #expect(try fm.contentsOfDirectory(atPath: user.old.path).isEmpty)
        #expect(fm.fileExists(atPath: user.new.appendingPathComponent("cover.jpg").path))
        // Our own goes.
        let own = try makePair("own")
        CoverArt.moveFiles(named: "cover", from: own.old, to: own.new, saved: "cover.jpg")
        #expect(try fm.contentsOfDirectory(atPath: own.old.path).isEmpty && fm.contentsOfDirectory(atPath: own.new.path).isEmpty)
        // Music of another disc is still there, so its cover stays.
        let shared = try makePair("shared")
        try Data().write(to: shared.old.appendingPathComponent("2-01.flac"))
        CoverArt.moveFiles(named: "cover", from: shared.old, to: shared.new, saved: "cover.jpg")
        #expect(try fm.contentsOfDirectory(atPath: shared.old.path).count == 2)
    }

    /// Renaming an album without a cover in macRipper used to delete the cover the user had put into its folder.
    @MainActor @Test func retaggingKeepsTheUsersCover() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(load: { [:] }, store: { _ in true })
        let previous = store.config
        defer { store.config = previous }
        store.config.musicPath = root.path
        store.config.audioFolderPattern = "{artist}/{album}"
        store.config.audioCoverFileName = "cover"
        let manager = JobManager(configStore: store, monitor: DiscMonitor())
        let old = root.appendingPathComponent("Unknown Artist/Unknown Album 2")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: old.appendingPathComponent("cover.jpg"))
        var job = Job(devicePath: "/dev/disk9")
        job.discType = .audioCD
        job.status = .success
        job.artist = "Unknown Artist"
        job.album = "Unknown Album"
        job.outputPath = old.path
        job.audioInfo = AudioAlbumInfo()
        manager.insertForDebug([job])
        // Still without a name: the numbered folder stays, "Unknown Album" belongs to another CD.
        manager.setIdentification(job.id) { $0.audioInfo?.genre = "Rock" }
        await manager.writeTagsToFiles(job.id)
        #expect(manager.job(job.id)?.outputPath == old.path)
        manager.setIdentification(job.id) { $0.artist = "Band"; $0.album = "Album" }
        await manager.writeTagsToFiles(job.id)
        #expect(manager.retagErrors[job.id] == nil)
        #expect(try Data(contentsOf: root.appendingPathComponent("Band/Album/cover.jpg")) == Data("mine".utf8))
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func recognizesNumberedFolders() {
        let base = URL(fileURLWithPath: "/Music/Unknown Artist/Unknown Album")
        #expect(JobManager.isNumbered(URL(fileURLWithPath: base.path + " 2"), of: base))
        #expect(!JobManager.isNumbered(base, of: base))
        #expect(!JobManager.isNumbered(URL(fileURLWithPath: base.path + " Live"), of: base))
    }

    @Test func olderJobsLoadWithoutTheCoverFileName() throws {
        let info = try JSONDecoder().decode(AudioAlbumInfo.self, from: Data(#"{"genre":"Rock"}"#.utf8))
        #expect(info.genre == "Rock" && info.savedCoverFile == nil)
    }
}

@Suite struct SecretStorageTests {
    /// Denying access to the Keychain must never replace the keys that are still in it.
    @MainActor @Test func failedReadNeverOverwritesTheKeychain() async throws {
        let readable = Box(false)
        let written = Box<[[String: String]]>([])
        let store = ConfigStore(load: { readable.value ? ["tmdbAPIKey": "stored"] : nil },
                                store: { secrets in written.change { $0.append(secrets) }; return true })
        try await wait { store.keychainProblem == .reading }
        #expect(!store.secretsLoaded)
        store.config.omdbAPIKey = "typed-by-the-test"
        store.flush()
        #expect(written.value.isEmpty)
        // A typed key must not end up in the plain settings file either.
        let file = try String(contentsOf: AppPaths.configFile, encoding: .utf8)
        #expect(!file.contains("typed-by-the-test"))
        // Once access is allowed, both are kept.
        readable.change { $0 = true }
        store.readKeychain()
        try await wait { store.secretsLoaded }
        store.flush()
        #expect(store.keychainProblem == nil)
        #expect(written.value.last?["tmdbAPIKey"] == "stored" && written.value.last?["omdbAPIKey"] == "typed-by-the-test")
    }

    @MainActor @Test func failedWriteIsReportedAndRepeated() async throws {
        let writable = Box(false)
        let store = ConfigStore(load: { [:] }, store: { _ in writable.value })
        try await wait { store.secretsLoaded }
        store.config.iftttKey = "key"
        store.flush()
        try await wait { store.keychainProblem == .writing }
        writable.change { $0 = true }
        store.rewriteKeychain()
        try await wait { store.keychainProblem == nil }
    }

    @MainActor private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }
}

@Suite struct WebInterfaceTests {
    @MainActor @Test func answersOnlyWithTheTokenAndReportsAUsedPort() async throws {
        let store = ConfigStore(load: { [:] }, store: { _ in true })
        let manager = JobManager(configStore: store, monitor: DiscMonitor())
        let server = WebServer(manager: manager), second = WebServer(manager: manager)
        defer { server.stop(); second.stop() }
        var config = AppConfig()
        config.webServerEnabled = true
        config.webServerPort = Int.random(in: 40_000...60_000)
        config.webServerToken = "secret"
        server.apply(config)
        let base = "http://127.0.0.1:\(config.webServerPort)"
        func status(_ arguments: [String]) async throws -> String {
            try await ProcessRunner().run("/usr/bin/curl", ["-s", "--retry", "5", "--retry-connrefused", "-m", "10", "-o", "/dev/null",
                                                            "-w", "%{http_code}"] + arguments)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(try await status(["\(base)/api/jobs"]) == "401")
        #expect(try await status(["\(base)/?token=wrong"]) == "401")
        #expect(try await status(["\(base)/?token=secret"]) == "200")
        #expect(try await status(["-H", "X-macRipper-Token: secret", "\(base)/api/jobs"]) == "200")
        // Actions need the header; a link on another page cannot trigger them.
        #expect(try await status(["-X", "POST", "\(base)/api/jobs/\(UUID().uuidString)/abandon?token=secret"]) == "401")
        #expect(server.problem == nil)

        second.apply(config)
        for _ in 0..<150 where second.problem == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(second.problem?.contains("\(config.webServerPort)") == true)
    }

    @Test func usedPortIsExplained() {
        #expect(WebServer.describe(NWError.posix(.EADDRINUSE), port: 8080) == "Port 8080 is used by another app. Choose a different one.")
    }
}

@Suite struct RecordingHardeningTests {
    private func tone(_ url: URL, seconds: Double, level: Float) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let count = AVAudioFrameCount(seconds * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        let data = try #require(buffer.floatChannelData)
        for i in 0..<Int(count) { data[0][i] = level * sin(Float(i) * 0.06) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    /// Undoing a title once dropped the side recorded after it, together with its tracks.
    @Test func undoKeepsWhatHappenedSince() {
        var side = AnalogSide(name: "Side A", fileName: "Side A.caf", duration: 100, sampleRate: 48_000, bitDepth: 24, channels: 2)
        side.tracks = [AnalogTrack(start: 0, end: 50)]
        var before = AnalogRecording(album: "Old")
        before.sides = [side]
        var after = before
        after.album = "New"
        after.sides[0].tracks[0].title = "Song"
        // Since then: another side, an export, a genre.
        var current = after
        current.sides.append(AnalogSide(name: "Side B", fileName: "Side B.caf", duration: 90, sampleRate: 48_000, bitDepth: 24, channels: 2))
        current.exportedFiles = ["01 - Song.flac"]
        current.exportedFolder = "/Music"
        current.genre = "Rock"
        current.revert(from: after, to: before)
        #expect(current.album == "Old" && current.sides[0].tracks == side.tracks)
        #expect(current.sides.count == 2 && current.genre == "Rock" && current.exportedFiles.count == 1)
        // Redo is the same change the other way round.
        current.revert(from: before, to: after)
        #expect(current.album == "New" && current.sides[0].tracks[0].title == "Song" && current.sides.count == 2)
        // A side deleted since does not come back without its audio file.
        current.sides.removeFirst()
        current.revert(from: after, to: before)
        #expect(current.sides.map(\.name) == ["Side B"])
    }

    @MainActor @Test func undoManagerRevertsAndRepeatsAnEdit() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ConfigStore(load: { [:] }, store: { _ in true })
        let previous = store.config
        defer { store.config = previous }
        store.config.analogRecordingsPath = folder.appendingPathComponent("Recordings").path
        let studio = AnalogStudio(configStore: store)
        let good = folder.appendingPathComponent("b.wav"), bad = folder.appendingPathComponent("a.wav")
        try tone(good, seconds: 3, level: 0.25)
        try Data("not audio".utf8).write(to: bad)
        await studio.importFiles([bad, good])
        // The unreadable file is named, leaves no gap in the side names, and the progress is gone.
        let recording = try #require(studio.recordings.first)
        #expect(recording.sides.map(\.name) == ["Side A"] && studio.importing == nil)
        #expect(studio.notice?.contains("a.wav") == true)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        studio.update(recording.id, undo: undo, action: "Change Album") { $0.album = "Changed" }
        undo.endUndoGrouping()
        studio.update(recording.id) { $0.exportedFolder = "/Music" }
        undo.undo()
        #expect(studio.recording(recording.id)?.album == "" && studio.recording(recording.id)?.exportedFolder == "/Music")
        undo.redo()
        #expect(studio.recording(recording.id)?.album == "Changed")
        studio.finishForQuit()
    }

    /// A missing overview file must not turn normalizing off.
    @Test func normalizesWithoutTheOverviewFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try tone(folder.appendingPathComponent("Side A.wav"), seconds: 2, level: 0.25)
        var recording = AnalogRecording()
        recording.folder = folder
        var side = AnalogSide(name: "Side A", fileName: "Side A.wav", duration: 2, sampleRate: 48_000, bitDepth: 32, channels: 1)
        side.tracks = [AnalogTrack(start: 0, end: 2)]
        recording.sides = [side]
        recording.export.normalizeTarget = 0
        let gain = try AnalogExporter(recording: recording, config: AppConfig(), runner: ProcessRunner(), log: nil).normalizationGain()
        #expect(abs(gain - 4) < 0.05)
    }

    @MainActor @Test func playbackStartsAtTheBeginningOfTheNextSide() {
        let playback = AnalogPlayback()
        playback.seek(1200, side: UUID())
        playback.stop()
        #expect(playback.time == 0)
    }

    @Test func typedNumbersStayWithinTheirLimits() {
        let box = Box(30)
        let binding = Binding(get: { box.value }, set: { new in box.change { $0 = new } }).clamped(to: 5...300)
        binding.wrappedValue = 1
        #expect(box.value == 5)
        binding.wrappedValue = 9999
        #expect(box.value == 300)
    }
}

// MARK: - The app's name

@Suite struct NameTests {
    /// The app decides by its process name whether it works with the real settings and history.
    @Test func onlyTheAppItselfUsesTheRealData() {
        #expect(!AppPaths.isIsolated(processName: "macRipper", environment: ["HOME": "/"]))
        #expect(!AppPaths.isIsolated(processName: "MacRipper", environment: [:]))
        #expect(AppPaths.isIsolated(processName: "macRipper", environment: ["MACRIPPER_DEMO": "1"]))
        #expect(AppPaths.isIsolated(processName: "macRipper", environment: ["XCTestBundlePath": "x"]))
        #expect(AppPaths.isIsolated(processName: "xctest", environment: [:]))
        #expect(AppPaths.isolated)
    }

    @Test func foldersOfOlderVersionsAreRenamed() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("name-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: parent) }
        let old = parent.appendingPathComponent("MacRipper"), new = parent.appendingPathComponent("macRipper")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("settings".utf8).write(to: old.appendingPathComponent("config.json"))

        // Once more must not change anything.
        for _ in 0..<2 {
            AppPaths.adoptSpelling(new)
            #expect(try fm.contentsOfDirectory(atPath: parent.path) == ["macRipper"])
            #expect(try String(contentsOf: new.appendingPathComponent("config.json"), encoding: .utf8) == "settings")
        }

        // On a case-sensitive volume both can exist; then neither is touched.
        try? fm.createDirectory(at: old, withIntermediateDirectories: false)
        let before = try fm.contentsOfDirectory(atPath: parent.path).sorted()
        AppPaths.adoptSpelling(new)
        #expect(try fm.contentsOfDirectory(atPath: parent.path).sorted() == before)
        #expect(try String(contentsOf: new.appendingPathComponent("config.json"), encoding: .utf8) == "settings")
    }

    @Test func untouchedNotificationTitlesGetTheNewSpelling() throws {
        let stored = """
            {"templateRipStartedTitle": "MacRipper: Rip started", "templateFinishedTitle": "MacRipper: {title} is ready",
             "templateFailedTitle": "MacRipper broke", "musicPath": "~/Music/MacRipper"}
            """
        let config = try AppConfig.decodeMerged(from: Data(stored.utf8))
        #expect(config.templateRipStartedTitle == "macRipper: Rip started")
        #expect(config.templateFinishedTitle == "macRipper: {title} is ready")
        // What the user wrote or chose stays.
        #expect(config.templateFailedTitle == "MacRipper broke")
        #expect(config.musicPath == "~/Music/MacRipper")
    }
}
