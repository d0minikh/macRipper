import Foundation
import AVFoundation
import AppKit
import Combine

/// Live values of the recorder, kept apart from `AnalogStudio` so only the meters redraw 20 times a second.
@MainActor
final class RecorderMeters: ObservableObject {
    @Published var levels = InputLevels()
    /// Highest level per channel over the last two seconds, drawn as a thin line on the meters.
    @Published var hold: [Float] = []
    @Published var clipped: [Bool] = []
    @Published var seconds: Double = 0
    /// Waveform of the running recording, one peak per 10 ms.
    @Published var peaks: [Float] = []
    private var holdTimes: [Date] = []

    /// Longest stretch of the live waveform kept: two minutes, more than the recorder page ever shows.
    static let livePeaks = 12_000

    /// Applies one update of the recorder. Every published value is assigned once, so the meters redraw once.
    func update(_ levels: InputLevels, newPeaks: [Float] = [], seconds: Double? = nil) {
        let now = Date()
        var hold = self.hold, clipped = self.clipped
        if hold.count != levels.peak.count {
            hold = levels.peak
            holdTimes = Array(repeating: now, count: levels.peak.count)
            clipped = levels.clipped
        }
        for (i, peak) in levels.peak.enumerated() {
            if peak >= hold[i] || now.timeIntervalSince(holdTimes[i]) > 2 {
                hold[i] = peak
                holdTimes[i] = now
            }
            if levels.clipped[i] { clipped[i] = true }
        }
        self.levels = levels
        if hold != self.hold { self.hold = hold }
        if clipped != self.clipped { self.clipped = clipped }
        if let seconds { self.seconds = seconds }
        if !newPeaks.isEmpty {
            var peaks = self.peaks
            peaks.append(contentsOf: newPeaks)
            if peaks.count > Self.livePeaks { peaks.removeFirst(peaks.count - Self.livePeaks) }
            self.peaks = peaks
        }
    }

    func resetClip() { clipped = clipped.map { _ in false } }

    func reset() {
        levels = InputLevels()
        hold = []
        clipped = []
        seconds = 0
        peaks = []
    }
}

/// Playback of a side in the editor; its own object, because the playhead moves 30 times a second.
@MainActor
final class AnalogPlayback: ObservableObject {
    @Published var time: Double = 0
    @Published private(set) var playingSide: UUID?
    private var player: AVAudioPlayer?
    private var playerSide: UUID?
    private var timer: Timer?
    /// Playback stops here (the end of a track played on its own).
    private var stopAt: Double?

    var isPlaying: Bool { playingSide != nil }

    func play(_ url: URL, side: UUID, from start: Double, until end: Double? = nil) {
        if playerSide != side || player == nil {
            player?.stop()
            player = try? AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            playerSide = side
        }
        guard let player else { return }
        player.currentTime = max(0, min(start, player.duration))
        stopAt = end
        player.play()
        playingSide = side
        time = player.currentTime
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes: the playhead keeps moving while a boundary is dragged or the window is resized.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func pause() {
        player?.pause()
        timer?.invalidate()
        timer = nil
        playingSide = nil
    }

    func stop() {
        pause()
        player = nil
        playerSide = nil
        // The next side starts at its beginning; the old position may lie beyond its end.
        time = 0
    }

    func seek(_ time: Double, side: UUID) {
        self.time = max(0, time)
        if playerSide == side, let player {
            player.currentTime = self.time
            stopAt = nil
        }
    }

    private func tick() {
        guard let player else { return }
        time = player.currentTime
        if let stopAt, time >= stopAt {
            pause()
            time = stopAt
        } else if !player.isPlaying {
            pause()
        }
    }
}

/// Digitizing records and tapes: the audio interfaces, the recorder, the recordings and their editing and export.
@MainActor
final class AnalogStudio: ObservableObject {
    enum RecorderState: Equatable { case idle, metering, recording, paused }

    let configStore: ConfigStore
    let meters = RecorderMeters()
    let playback = AnalogPlayback()

    @Published private(set) var recordings: [AnalogRecording] = []
    @Published private(set) var devices: [AudioInputDevice] = []
    @Published private(set) var state: RecorderState = .idle
    @Published private(set) var meterError: String?
    /// Set when the interface does not run at the chosen sample rate, e.g. because another app uses it.
    @Published private(set) var formatNote: String?
    @Published private(set) var permissionDenied = false
    @Published private(set) var peaks: [UUID: WaveformPeaks] = [:]
    @Published private(set) var exporting: [UUID: AnalogExporter.Progress] = [:]
    /// What the running import is doing; copying and analyzing whole sides takes a while.
    @Published private(set) var importing: AnalogExporter.Progress?
    @Published var gain: Float?
    /// The recording the next side is added to; nil starts a new recording.
    @Published var appendTarget: UUID?
    @Published var newTitle = ""
    @Published var notice: String?
    /// Set when a recording should be shown, e.g. right after it was recorded; the window opens it.
    @Published var openRequest: UUID?
    /// Set to show the recorder page, e.g. to record the next side of a recording.
    @Published var openRecorder = false

    private let recorder = AnalogRecorder()
    private var deviceObserver: AudioDevices.PropertyObserver?
    private var current: (recordingID: UUID, sideID: UUID, url: URL)?
    private var activity: NSObjectProtocol?
    private var heardSound = false
    private var silentSince: Double?
    private var exportTasks: [UUID: Task<Void, Never>] = [:]
    /// The recorder page is open; only then is the input open (and the microphone indicator on).
    private var meteringWanted = false
    /// Reopens the input after the audio configuration changed while metering.
    private var reopenTask: Task<Void, Never>?
    /// When the input was stopped by configuration changes lately; too many in a row means something keeps changing it.
    private var interruptions: [Date] = []
    private var loadingPeaks: Set<UUID> = []
    /// Project files are written here, off the main thread and in order.
    private let saveQueue = DispatchQueue(label: "macRipper.AnalogStudio.save", qos: .utility)
    private var cancellables: Set<AnyCancellable> = []

    init(configStore: ConfigStore) {
        self.configStore = configStore
        recorder.onLevels = { [weak self] levels, newPeaks, frames in self?.received(levels, newPeaks, frames) }
        recorder.onInterrupted = { [weak self] in self?.interrupted() }
        recorder.onWriteFailed = { [weak self] error in self?.writeFailed(error) }
        // Interfaces are looked at only once the recorder page opens; most launches never need them.
        loadRecordings()
        // Another recordings folder in Settings: show the recordings there.
        configStore.$config
            .map(\.analogRecordingsPath)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.isRecording else { return }
                self.playback.stop()
                self.peaks = [:]
                self.loadRecordings()
            }
            .store(in: &cancellables)
    }

    var config: AppConfig { configStore.config }
    var isRecording: Bool { state == .recording || state == .paused }
    var recordingsRoot: URL {
        // Test runs and debug launches keep their recordings apart, like the rest of their data.
        // Older settings spell the default folder "MacRipper Recordings".
        if AppPaths.isolated,
           config.analogRecordingsPath.caseInsensitiveCompare(AppConfig().analogRecordingsPath) == .orderedSame {
            return AppConfig.expand("~/Music/macRipper-Debug Recordings")
        }
        return AppConfig.expand(config.analogRecordingsPath)
    }

    func recording(_ id: UUID) -> AnalogRecording? { recordings.first { $0.id == id } }

    var sortedRecordings: [AnalogRecording] { recordings.sorted { $0.created > $1.created } }

    // MARK: Devices

    /// The chosen interface; until one is chosen, the Mac's default input.
    var selectedDevice: AudioInputDevice? {
        if let chosen = devices.first(where: { $0.uid == config.analogDeviceUID }) { return chosen }
        return devices.first { $0.uid == defaultInputUID } ?? devices.first
    }

    /// Read with the device list. The transport row redraws with the meters, 20 times a second, and asking Core Audio
    /// for the default input on every redraw cost CPU the whole time the recorder page was open.
    private var defaultInputUID: String?

    func refreshDevices() {
        defaultInputUID = AudioDevices.defaultInputUID()
        devices = AudioDevices.inputDevices()
        if let device = selectedDevice { gain = AudioDevices.gain(of: device.id) }
    }

    private func devicesChanged() {
        let before = selectedDevice?.uid
        refreshDevices()
        guard meteringWanted, !isRecording else { return }
        // A device that disappeared while metering: switch to what is there now. An interface connected while the page
        // showed "No input": open it.
        if before != selectedDevice?.uid || (state == .idle && meterError == nil) { restartMetering() }
    }

    func selectDevice(_ uid: String) {
        configStore.config.analogDeviceUID = uid
        if let device = selectedDevice {
            if !device.channelChoices.contains(where: { $0.channels == config.analogChannels }) {
                configStore.config.analogChannels = device.channelChoices.first?.channels ?? [0]
            }
            configStore.config.analogSampleRate = preferredRate(device)
            configStore.config.analogBitDepth = preferredBitDepth(device, rate: config.analogSampleRate)
            gain = AudioDevices.gain(of: device.id)
        }
        restartMetering()
    }

    /// The chosen inputs, or the interface's first ones if it does not have those.
    func usedChannels(_ device: AudioInputDevice) -> [Int] {
        device.channelChoices.contains { $0.channels == config.analogChannels }
            ? config.analogChannels : (device.channelChoices.first?.channels ?? [0])
    }

    func preferredRate(_ device: AudioInputDevice) -> Double {
        let rates = device.sampleRates
        if rates.isEmpty || rates.contains(config.analogSampleRate) { return config.analogSampleRate }
        return [96_000, 48_000, 44_100].first(where: rates.contains) ?? rates.last ?? 48_000
    }

    func preferredBitDepth(_ device: AudioInputDevice, rate: Double) -> Int {
        let depths = device.bitDepths(at: rate)
        if depths.contains(config.analogBitDepth) { return config.analogBitDepth }
        return depths.filter { $0 <= 24 }.max() ?? depths.first ?? 24
    }

    func setSampleRate(_ rate: Double) {
        configStore.config.analogSampleRate = rate
        if let device = selectedDevice { configStore.config.analogBitDepth = preferredBitDepth(device, rate: rate) }
        restartMetering()
    }

    func setBitDepth(_ bits: Int) {
        configStore.config.analogBitDepth = bits
        restartMetering()
    }

    func setChannels(_ channels: [Int]) {
        configStore.config.analogChannels = channels
        restartMetering()
    }

    func setMonitor(_ on: Bool) {
        configStore.config.analogMonitor = on
        restartMetering()
    }

    func setSource(_ source: UInt32) {
        guard let device = selectedDevice else { return }
        AudioDevices.setSource(source, of: device.id)
        refreshDevices()
    }

    func setGain(_ value: Float) {
        guard let device = selectedDevice else { return }
        AudioDevices.setGain(value, of: device.id)
        gain = value
    }

    // MARK: Metering

    /// Opens the interface so the levels show, while the recorder page is visible. Asks for microphone access the
    /// first time.
    func startMetering() {
        meteringWanted = true
        interruptions = []
        if deviceObserver == nil {
            deviceObserver = AudioDevices.observeDevices { [weak self] in self?.devicesChanged() }
            refreshDevices()
        }
        openInput()
    }

    /// Opens the interface. `applyFormat` sets the chosen sample rate and bit depth on it; reopening after a
    /// configuration change does not, so it never fights another app over the interface's format.
    private func openInput(applyFormat: Bool = true) {
        guard meteringWanted, !isRecording, state != .metering else { return }
        reopenTask?.cancel()
        reopenTask = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                permissionDenied = !granted
                // The page may have been closed while macOS asked.
                if granted { openInput() }
            }
            return
        case .denied, .restricted:
            permissionDenied = true
            return
        default:
            permissionDenied = false
        }
        guard let device = selectedDevice else {
            meterError = nil
            state = .idle
            return
        }
        let channels = usedChannels(device)
        let rate = preferredRate(device)
        let configuration = AnalogRecorder.Configuration(
            deviceID: device.id, channels: channels, sampleRate: rate,
            bitDepth: preferredBitDepth(device, rate: rate), monitor: config.analogMonitor)
        do {
            try recorder.start(configuration, applyFormat: applyFormat)
            meterError = nil
            state = .metering
            meters.reset()
            refreshDevices()
            let actual = recorder.configuration?.sampleRate ?? rate
            formatNote = actual == rate ? nil
                : "The interface runs at \(AnalogFormat.rateLabel(actual)), probably because another app uses it. macRipper records at \(AnalogFormat.rateLabel(actual))."
        } catch {
            meterError = error.localizedDescription
            state = .idle
        }
    }

    func stopMetering() {
        meteringWanted = false
        reopenTask?.cancel()
        reopenTask = nil
        guard state == .metering else { return }
        recorder.stop()
        state = .idle
        meters.reset()
    }

    private func restartMetering() {
        guard !isRecording, meteringWanted else { return }
        recorder.stop()
        state = .idle
        openInput()
    }

    /// Reopens the input shortly after it stopped, at whatever format the interface now runs at. The state stays
    /// `.metering` meanwhile, so the page does not flash "Opening the input…" for every change; recording only starts
    /// once the input runs again.
    private func scheduleReopen(after delay: Duration) {
        reopenTask?.cancel()
        reopenTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.meteringWanted, !self.isRecording else { return }
            self.reopenTask = nil
            self.refreshDevices()
            self.recorder.stop()
            // Set back to .metering by openInput in the same turn when it succeeds, so the page never shows it.
            self.state = .idle
            self.openInput(applyFormat: false)
            // The interface may still be coming back (after a format change or reconnecting): try again a little later.
            if self.state == .idle, self.selectedDevice != nil, !self.permissionDenied, self.noteInterruption() {
                self.scheduleReopen(after: .seconds(1))
            }
        }
    }

    /// Counts a stop of the input; false when it happened too often lately to keep reopening it automatically.
    private func noteInterruption() -> Bool {
        let now = Date()
        interruptions = interruptions.filter { now.timeIntervalSince($0) < 30 } + [now]
        guard interruptions.count > 5 else { return true }
        reopenTask?.cancel()
        reopenTask = nil
        recorder.stop()
        state = .idle
        AnalogRecorder.log.error("Input stopped too often; not reopening it automatically")
        meterError = "The audio interface keeps stopping or changing its format, probably because another app is using it. Quit that app or choose another input, then open this page again."
        return false
    }

    private func received(_ levels: InputLevels, _ newPeaks: [Float], _ frames: Int64) {
        // Levels the interface delivered just before it was closed.
        guard state != .idle else { return }
        guard isRecording, let rate = recorder.configuration?.sampleRate else {
            meters.update(levels)
            return
        }
        meters.update(levels, newPeaks: newPeaks, seconds: Double(frames) / rate)
        // Stop at the end of a side: after the music has started, a long stretch of silence.
        let limit = Double(config.analogAutoStopSeconds)
        guard state == .recording, limit > 0 else { return }
        let loudness = AnalogFormat.decibels(levels.rms.max() ?? 0)
        if loudness > -30 { heardSound = true }
        if loudness > -50 {
            silentSince = nil
        } else if heardSound {
            if silentSince == nil { silentSince = meters.seconds }
            if let since = silentSince, meters.seconds - since >= limit {
                stopRecording(trimmingTo: since + 2)
                notice = "Recording stopped after \(Int(limit)) seconds of silence."
            }
        }
    }

    /// The input stopped on its own: another app changed the interface's sample rate or inputs, the interface went
    /// away, or it delivered no audio for a while. A recording continues into the same file when the interface still
    /// delivers the same format. Nothing is forced back onto the interface, so macRipper never fights another app over
    /// its format.
    private func interrupted() {
        guard !recorder.isRunning else { return }
        if isRecording, let configuration = recorder.configuration {
            refreshDevices()
            if devices.contains(where: { $0.id == configuration.deviceID }),
               (try? recorder.start(configuration, keepingRecording: true, applyFormat: false)) != nil {
                return
            }
            stopRecording()
            notice = "The audio interface stopped delivering audio. The recording was saved up to that point."
        }
        recorder.stop()
        guard meteringWanted else {
            state = .idle
            return
        }
        if noteInterruption() { scheduleReopen(after: .milliseconds(300)) }
    }

    /// Writing the file failed, usually because the disk is full. What was written stays usable.
    private func writeFailed(_ error: Error) {
        guard isRecording else { return }
        stopRecording()
        notice = "The recording stopped because it could not be written: \(error.localizedDescription). What was recorded until then is kept."
    }

    // MARK: Recording

    func startRecording() {
        guard state == .metering, let device = selectedDevice, let configuration = recorder.configuration else { return }
        playback.stop()
        var recording: AnalogRecording
        if let target = appendTarget, let existing = self.recording(target) {
            recording = existing
        } else {
            recording = AnalogRecording(medium: config.analogMedium, album: newTitle.trimmingCharacters(in: .whitespaces))
            do {
                recording.folder = try makeFolder(for: recording)
            } catch {
                notice = "The recordings folder cannot be created: \(error.localizedDescription)"
                return
            }
        }
        let sideName = recording.medium.sideName(recording.sides.count)
        var fileName = "\(sideName).caf"
        var n = 2
        while FileManager.default.fileExists(atPath: recording.folder.appendingPathComponent(fileName).path) {
            fileName = "\(sideName) \(n).caf"
            n += 1
        }
        let url = recording.folder.appendingPathComponent(fileName)
        let bits = configuration.bitDepth
        do {
            try recorder.beginRecording(to: url, bitDepth: bits, dither: (device.currentBitDepth ?? 24) > 16)
        } catch {
            if recording.sides.isEmpty { try? FileManager.default.removeItem(at: recording.folder) }
            notice = "The recording cannot be started: \(error.localizedDescription)"
            return
        }
        let channelChoice = device.channelChoices.first { $0.channels == configuration.channels }
        let side = AnalogSide(name: sideName, fileName: fileName, sampleRate: configuration.sampleRate, bitDepth: bits,
                              channels: configuration.channels.count,
                              source: [device.name, channelChoice?.label].compactMap { $0 }.joined(separator: " · "))
        recording.sides.append(side)
        // Saved at once: if the app ends unexpectedly, the recording is found and its audio read back.
        upsert(recording)
        current = (recording.id, side.id, url)
        meters.reset()
        heardSound = false
        silentSince = nil
        state = .recording
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Recording a record or tape")
    }

    func togglePause() {
        switch state {
        case .recording:
            recorder.setPaused(true)
            state = .paused
        case .paused:
            recorder.setPaused(false)
            state = .recording
        default: break
        }
    }

    /// Finishes the file, finds the songs in it and opens the recording in the editor. `waitForAnalysis` finds the
    /// songs and writes the waveform before returning, for when the app quits right after.
    func stopRecording(trimmingTo limit: Double? = nil, waitForAnalysis: Bool = false) {
        guard isRecording, let current else { return }
        self.current = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        state = .metering
        let result = recorder.finishRecording()
        if let error = result.error {
            notice = "The recording could not be written completely: \(error.localizedDescription). What was recorded until then is kept."
        }
        guard var recording = recording(current.recordingID),
              let index = recording.sides.firstIndex(where: { $0.id == current.sideID }) else { return }
        var side = recording.sides[index]
        side.duration = Double(result.frames) / side.sampleRate
        if side.duration < 1 {
            // Nothing worth keeping.
            try? FileManager.default.removeItem(at: current.url)
            recording.sides.remove(at: index)
            if recording.sides.isEmpty, appendTarget != recording.id {
                try? FileManager.default.removeItem(at: recording.folder)
                recordings.removeAll { $0.id == recording.id }
            } else {
                upsert(recording)
            }
            meters.reset()
            return
        }
        var peaks = result.peaks
        if let limit, limit < side.duration {
            // Auto-stop: the silent end stays in the file, but no track reaches into it.
            side.duration = max(1, min(side.duration, limit))
            peaks.peak = Array(peaks.peak.prefix(Int(side.duration * WaveformPeaks.bucketsPerSecond)))
            peaks.rms = Array(peaks.rms.prefix(peaks.peak.count))
        }
        self.peaks[side.id] = peaks
        recording.sides[index] = side
        upsert(recording)
        meters.reset()
        appendTarget = nil
        newTitle = ""
        openRequest = recording.id
        // Finding the tracks and writing the overview take a moment for a long side; the editor opens meanwhile.
        let peaksURL = recording.peaksURL(side), recordingID = recording.id, sideID = side.id
        let useTracks: ([AnalogTrack]) -> Void = { [weak self] found in
            self?.update(recordingID) { recording in
                guard let s = recording.sides.firstIndex(where: { $0.id == sideID }), recording.sides[s].tracks.isEmpty else { return }
                recording.sides[s].tracks = found
            }
        }
        if waitForAnalysis {
            // A task would not finish before the app ends; the side would open without tracks next time.
            useTracks(Self.findTracks(peaks, writingTo: peaksURL))
        } else {
            Task {
                useTracks(await Task.detached(priority: .userInitiated) { Self.findTracks(peaks, writingTo: peaksURL) }.value)
            }
        }
    }

    /// Writes the waveform overview of a finished side and finds the songs in it.
    nonisolated private static func findTracks(_ peaks: WaveformPeaks, writingTo peaksURL: URL) -> [AnalogTrack] {
        try? peaks.encoded().write(to: peaksURL, options: .atomic)
        var settings = TrackDetector.Settings()
        settings.threshold = TrackDetector.suggestedThreshold(peaks.rms)
        return TrackDetector.detect(peaks, settings: settings).map { AnalogTrack(start: $0.start, end: $0.end) }
    }

    /// Stops a running recording when the app quits, so the file is complete, closes the input and writes pending
    /// project files.
    func finishForQuit() {
        if isRecording { stopRecording(waitForAnalysis: true) }
        meteringWanted = false
        reopenTask?.cancel()
        reopenTask = nil
        recorder.stop()
        state = .idle
        saveQueue.sync {}
    }

    // MARK: Recordings on disk

    private func makeFolder(for recording: AnalogRecording) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = recording.album.isEmpty ? recording.medium.shortLabel : AudioRipper.sanitize(recording.album)
        var folder = recordingsRoot.appendingPathComponent("\(base) \(formatter.string(from: recording.created))", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = recordingsRoot.appendingPathComponent("\(base) \(formatter.string(from: recording.created)) \(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static let projectFileName = "Recording.json"

    func loadRecordings() {
        let root = recordingsRoot
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var loaded: [AnalogRecording] = []
        for folder in folders {
            let file = folder.appendingPathComponent(Self.projectFileName)
            guard let data = try? Data(contentsOf: file), data.count < 16 << 20,
                  var recording = try? AnalogRecording.decodeLenient(data) else { continue }
            recording.folder = folder
            recording.sanitize()
            // A copied recording folder has the same ID; it becomes a recording of its own.
            if loaded.contains(where: { $0.id == recording.id }) {
                recording.id = UUID()
                save(recording)
            }
            // A side that was still recording when the app ended: take its length from the file.
            for index in recording.sides.indices where recording.sides[index].duration == 0 {
                let url = recording.fileURL(recording.sides[index])
                if let file = try? AVAudioFile(forReading: url) {
                    recording.sides[index].duration = Double(file.length) / file.fileFormat.sampleRate
                }
            }
            recording.sides.removeAll { $0.duration == 0 }
            loaded.append(recording)
        }
        recordings = loaded
    }

    /// Writes the project file on a background queue; encoding a recording takes microseconds, writing can wait on
    /// a slow disk.
    private func save(_ recording: AnalogRecording) {
        let data: Data
        do {
            data = try JSONEncoder.analog.encode(recording)
        } catch {
            notice = "“\(recording.displayTitle)” could not be saved: \(error.localizedDescription)"
            return
        }
        let url = recording.folder.appendingPathComponent(Self.projectFileName), title = recording.displayTitle
        saveQueue.async { [weak self] in
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.notice = "“\(title)” could not be saved: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func upsert(_ recording: AnalogRecording) {
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        } else {
            recordings.append(recording)
        }
        save(recording)
    }

    /// Moves the recording with its audio to the Trash.
    func delete(_ id: UUID) {
        guard let recording = recording(id), current?.recordingID != id else { return }
        playback.stop()
        exportTasks[id]?.cancel()
        do {
            try FileManager.default.trashItem(at: recording.folder, resultingItemURL: nil)
        } catch {
            notice = "“\(recording.displayTitle)” could not be moved to the Trash: \(error.localizedDescription)"
            return
        }
        recordings.removeAll { $0.id == id }
        for side in recording.sides { peaks[side.id] = nil }
        if appendTarget == id { appendTarget = nil }
        // The cover lives in Application Support, named after the recording.
        if let cover = recording.cover, cover.url.deletingLastPathComponent().standardizedFileURL == CoverArt.coversFolder.standardizedFileURL {
            try? FileManager.default.removeItem(at: cover.url)
        }
    }

    /// Makes a recording from audio files digitized elsewhere; every file becomes one side.
    func importFiles(_ urls: [URL]) async {
        let files = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !files.isEmpty, importing == nil else { return }
        importing = AnalogExporter.Progress(fraction: 0, message: "Preparing")
        defer { importing = nil }
        var recording = AnalogRecording(medium: config.analogMedium,
                                        album: files.count == 1 ? files[0].deletingPathExtension().lastPathComponent : "")
        do {
            recording.folder = try makeFolder(for: recording)
        } catch {
            notice = "The recordings folder cannot be created: \(error.localizedDescription)"
            return
        }
        var failures: [String] = []
        for (index, file) in files.enumerated() {
            importing = AnalogExporter.Progress(fraction: Double(index) / Double(files.count),
                                                message: "Importing \(file.lastPathComponent)")
            // Files that cannot be read leave no gap in the side names.
            let name = recording.medium.sideName(recording.sides.count)
            let fileName = "\(name).\(file.pathExtension.lowercased())"
            let target = recording.folder.appendingPathComponent(fileName)
            do {
                let audio = try AVAudioFile(forReading: file)
                guard audio.length > 0 else { throw RipError.failed("The file contains no audio.") }
                let settings = audio.fileFormat.settings
                let bits = (settings[AVLinearPCMBitDepthKey] as? Int) ?? 24
                try await Task.detached { try FileManager.default.copyItem(at: file, to: target) }.value
                var side = AnalogSide(name: name, fileName: fileName, duration: Double(audio.length) / audio.fileFormat.sampleRate,
                                      sampleRate: audio.fileFormat.sampleRate, bitDepth: bits == 32 ? 32 : (bits <= 16 ? 16 : 24),
                                      channels: Int(audio.fileFormat.channelCount), source: "Imported from \(file.lastPathComponent)")
                let peaksURL = recording.peaksURL(side)
                let (peaks, tracks) = try await Task.detached(priority: .userInitiated) { () -> (WaveformPeaks, [AnalogTrack]) in
                    let peaks = try PeakAnalyzer.analyze(target)
                    try? peaks.encoded().write(to: peaksURL, options: .atomic)
                    var detector = TrackDetector.Settings()
                    detector.threshold = TrackDetector.suggestedThreshold(peaks.rms)
                    return (peaks, TrackDetector.detect(peaks, settings: detector).map { AnalogTrack(start: $0.start, end: $0.end) })
                }.value
                self.peaks[side.id] = peaks
                side.tracks = tracks
                recording.sides.append(side)
            } catch {
                try? FileManager.default.removeItem(at: target)
                failures.append("\(file.lastPathComponent) cannot be imported: \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty { notice = failures.joined(separator: "\n") }
        guard !recording.sides.isEmpty else {
            try? FileManager.default.removeItem(at: recording.folder)
            return
        }
        upsert(recording)
        openRequest = recording.id
    }

    func chooseAndImport() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio]
        panel.prompt = "Import"
        panel.message = "Choose recordings of whole record or tape sides (WAV, AIFF, CAF, FLAC). Each file becomes one side."
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await importFiles(urls) }
    }

    // MARK: Waveforms

    /// The waveform of a side, read from its overview file or, if that is missing, computed from the audio.
    func loadPeaks(_ recordingID: UUID, side sideID: UUID) async {
        guard peaks[sideID] == nil, !loadingPeaks.contains(sideID), let recording = recording(recordingID),
              let side = recording.sides.first(where: { $0.id == sideID }) else { return }
        loadingPeaks.insert(sideID)
        defer { loadingPeaks.remove(sideID) }
        let peaksURL = recording.peaksURL(side), audioURL = recording.fileURL(side)
        let loaded = await Task.detached(priority: .userInitiated) { () -> WaveformPeaks? in
            if let data = try? Data(contentsOf: peaksURL), let peaks = WaveformPeaks(data: data) { return peaks }
            guard let peaks = try? PeakAnalyzer.analyze(audioURL) else { return nil }
            try? peaks.encoded().write(to: peaksURL, options: .atomic)
            return peaks
        }.value
        if let loaded { peaks[sideID] = loaded }
    }

    // MARK: Editing

    /// Changes a recording and saves it. With an undo manager, the change can be undone with ⌘Z.
    func update(_ id: UUID, undo: UndoManager? = nil, action: String = "", _ change: (inout AnalogRecording) -> Void) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        let before = recordings[index]
        var after = before
        change(&after)
        guard after != before else { return }
        recordings[index] = after
        save(after)
        if let undo {
            registerUndo(undo, from: after, to: before, action: action)
        }
    }

    private func registerUndo(_ undo: UndoManager, from after: AnalogRecording, to before: AnalogRecording, action: String) {
        undo.registerUndo(withTarget: self) { studio in
            MainActor.assumeIsolated {
                guard var recording = studio.recording(before.id) else { return }
                recording.revert(from: after, to: before)
                studio.upsert(recording)
                studio.registerUndo(undo, from: before, to: after, action: action)
            }
        }
        if !action.isEmpty { undo.setActionName(action) }
    }

    /// Splits the track under `time` in two. A side without tracks is split into two tracks at that point.
    func split(_ id: UUID, side sideID: UUID, at time: Double, undo: UndoManager?) -> UUID? {
        var created: UUID?
        update(id, undo: undo, action: "Split Track") { recording in
            guard let s = recording.sides.firstIndex(where: { $0.id == sideID }) else { return }
            var tracks = recording.sides[s].tracks
            if tracks.isEmpty {
                let duration = recording.sides[s].duration
                guard time > 0.5, time < duration - 0.5 else { return }
                tracks = [AnalogTrack(start: 0, end: time), AnalogTrack(start: time, end: duration)]
                created = tracks[1].id
            } else if let t = tracks.firstIndex(where: { $0.start + 0.2 < time && time < $0.end - 0.2 }) {
                let second = AnalogTrack(start: time, end: tracks[t].end)
                tracks[t].end = time
                tracks.insert(second, at: t + 1)
                created = second.id
            }
            recording.sides[s].tracks = tracks
        }
        return created
    }

    /// Adds a track for the gap around `time`, between the neighbouring tracks.
    func addTrack(_ id: UUID, side sideID: UUID, at time: Double, undo: UndoManager?) -> UUID? {
        var created: UUID?
        update(id, undo: undo, action: "Add Track") { recording in
            guard let s = recording.sides.firstIndex(where: { $0.id == sideID }) else { return }
            var tracks = recording.sides[s].tracks
            guard !tracks.contains(where: { $0.start <= time && time <= $0.end }) else { return }
            let start = tracks.last(where: { $0.end <= time })?.end ?? 0
            let end = tracks.first(where: { $0.start >= time })?.start ?? recording.sides[s].duration
            guard end - start > 0.5 else { return }
            let track = AnalogTrack(start: start, end: end)
            tracks.append(track)
            tracks.sort { $0.start < $1.start }
            recording.sides[s].tracks = tracks
            created = track.id
        }
        return created
    }

    func removeTracks(_ id: UUID, _ trackIDs: Set<UUID>, undo: UndoManager?) {
        update(id, undo: undo, action: trackIDs.count == 1 ? "Remove Track" : "Remove Tracks") { recording in
            for s in recording.sides.indices { recording.sides[s].tracks.removeAll { trackIDs.contains($0.id) } }
        }
    }

    /// Joins a track with the one after it, keeping the first track's tags.
    func joinWithNext(_ id: UUID, track trackID: UUID, undo: UndoManager?) {
        update(id, undo: undo, action: "Join Tracks") { recording in
            for s in recording.sides.indices {
                guard let t = recording.sides[s].tracks.firstIndex(where: { $0.id == trackID }),
                      t + 1 < recording.sides[s].tracks.count else { continue }
                recording.sides[s].tracks[t].end = recording.sides[s].tracks[t + 1].end
                recording.sides[s].tracks.remove(at: t + 1)
            }
        }
    }

    /// Moves the start or end of a track, without overlapping its neighbours.
    func moveBoundary(_ id: UUID, track trackID: UUID, start: Bool, to time: Double, undo: UndoManager?) {
        update(id, undo: undo, action: "Move Track Boundary") { recording in
            for s in recording.sides.indices {
                let tracks = recording.sides[s].tracks
                guard let t = tracks.firstIndex(where: { $0.id == trackID }) else { continue }
                if start {
                    let lower = t > 0 ? tracks[t - 1].end : 0
                    recording.sides[s].tracks[t].start = min(max(time, lower), tracks[t].end - 0.5)
                } else {
                    let upper = t + 1 < tracks.count ? tracks[t + 1].start : recording.sides[s].duration
                    recording.sides[s].tracks[t].end = max(min(time, upper), tracks[t].start + 0.5)
                }
            }
        }
    }

    /// Replaces the tracks of a side with the songs found in its loudness. Titles stay with the tracks in order.
    func detectTracks(_ id: UUID, side sideID: UUID, settings: TrackDetector.Settings, undo: UndoManager?) -> Int {
        guard let peaks = peaks[sideID] else { return 0 }
        let found = TrackDetector.detect(peaks, settings: settings)
        update(id, undo: undo, action: "Detect Tracks") { recording in
            guard let s = recording.sides.firstIndex(where: { $0.id == sideID }) else { return }
            let old = recording.sides[s].tracks
            recording.sides[s].tracks = found.enumerated().map { index, range in
                var track = index < old.count ? old[index] : AnalogTrack(start: 0, end: 0)
                if index >= old.count { track.id = UUID() }
                track.start = range.start
                track.end = range.end
                return track
            }
        }
        return found.count
    }

    func removeSide(_ id: UUID, side sideID: UUID) {
        guard current?.sideID != sideID, let recording = recording(id),
              let side = recording.sides.first(where: { $0.id == sideID }) else { return }
        playback.stop()
        try? FileManager.default.trashItem(at: recording.fileURL(side), resultingItemURL: nil)
        try? FileManager.default.removeItem(at: recording.peaksURL(side))
        update(id) { $0.sides.removeAll { $0.id == sideID } }
        peaks[sideID] = nil
    }

    /// Takes over album and song tags of a MusicBrainz release. Songs are assigned in order, across all sides.
    func apply(_ release: AudioRelease, to id: UUID, undo: UndoManager?) {
        let media = release.discTracks.isEmpty ? [release.discNumber: release.tracks] : release.discTracks
        let releaseTracks = media.keys.sorted().flatMap { media[$0] ?? [] }
        update(id, undo: undo, action: "Use MusicBrainz Tags") { recording in
            recording.album = release.title
            recording.albumArtist = release.artist
            recording.albumArtistSort = release.artistSort
            recording.date = release.date.isEmpty ? release.originalDate : release.date
            recording.genre = release.genre.isEmpty ? recording.genre : release.genre
            recording.label = release.label
            recording.catalogNumber = release.catalogNumber
            recording.barcode = release.barcode
            recording.country = release.country
            recording.compilation = release.isCompilation
            recording.musicBrainzReleaseID = release.id
            recording.musicBrainzReleaseGroupID = release.releaseGroupID
            recording.musicBrainzAlbumArtistID = release.artistID
            var n = 0
            for s in recording.sides.indices {
                for t in recording.sides[s].tracks.indices {
                    defer { n += 1 }
                    guard n < releaseTracks.count else { continue }
                    let info = releaseTracks[n]
                    recording.sides[s].tracks[t].title = info.title
                    recording.sides[s].tracks[t].artist = info.artist == release.artist ? "" : info.artist
                    recording.sides[s].tracks[t].artistID = info.artistID
                    recording.sides[s].tracks[t].recordingID = info.recordingID
                    recording.sides[s].tracks[t].releaseTrackID = info.releaseTrackID
                }
            }
        }
    }

    // MARK: Cover

    func setCover(fromFile file: URL, for id: UUID) throws {
        let cover = try CoverArt.importFile(file, jobID: id)
        update(id) { $0.cover = cover }
    }

    func useCover(_ candidate: CoverCandidate, for id: UUID) async throws {
        let (data, info) = try await CoverArt.download(candidate)
        let cover = try CoverArt.store(data, info: info, source: candidate.source, jobID: id)
        update(id) { $0.cover = cover }
    }

    func coverCandidates(for id: UUID) async -> [CoverCandidate] {
        guard let recording = recording(id) else { return [] }
        return await CoverArt.candidates(releaseID: recording.musicBrainzReleaseID,
                                         releaseGroupID: recording.musicBrainzReleaseGroupID,
                                         artist: recording.albumArtist, album: recording.album,
                                         trackCount: recording.trackCount,
                                         includeAppleMusic: config.audioCoverFromAppleMusic)
    }

    /// The best cover of a release, as during CD identification.
    func useBestCover(of release: AudioRelease, for id: UUID) async -> Bool {
        guard let (candidate, data, info) = await CoverArt.findBest(
            releaseID: release.id, releaseGroupID: release.releaseGroupID, artist: release.artist, album: release.title,
            trackCount: release.trackCount, includeAppleMusic: config.audioCoverFromAppleMusic, log: nil),
            let cover = try? CoverArt.store(data, info: info, source: candidate.source, jobID: id) else { return false }
        update(id) { $0.cover = cover }
        return true
    }

    // MARK: Export

    func export(_ id: UUID) {
        guard exportTasks[id] == nil, let recording = recording(id) else { return }
        let config = config
        exporting[id] = AnalogExporter.Progress(fraction: 0, message: "Preparing")
        exportTasks[id] = Task { [weak self] in
            let log = JobLogger(url: AppPaths.logs.appendingPathComponent("Export \(recording.id.uuidString).log"))
            log.write("Exporting “\(recording.displayTitle)” as \(recording.export.format.label)")
            let exporter = AnalogExporter(recording: recording, config: config, runner: ProcessRunner(), log: log)
            do {
                let (folder, files) = try await exporter.export { [weak self] progress in
                    if self?.exporting[id] != nil { self?.exporting[id] = progress }
                }
                self?.update(id) {
                    $0.exportedFolder = folder.path
                    $0.exportedFiles = files
                    $0.exported = Date()
                }
                self?.notice = "“\(recording.displayTitle)” was exported to \(folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))."
            } catch is CancellationError {
                log.write("Cancelled")
            } catch {
                log.write("Failed: \(error.localizedDescription)")
                self?.notice = "Export of “\(recording.displayTitle)” failed: \(error.localizedDescription)"
            }
            self?.exporting[id] = nil
            self?.exportTasks[id] = nil
        }
    }

    func cancelExport(_ id: UUID) { exportTasks[id]?.cancel() }
}

extension JSONEncoder {
    static let analog: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}

extension JSONDecoder {
    static let analog: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
