import SwiftUI

/// Sheets of the recording editor, opened from the toolbar, the inspector and the menus.
enum AnalogSheet: Identifiable {
    case lookup(UUID), covers(UUID), detect(UUID, side: UUID)
    var id: String {
        switch self {
        case .lookup(let id): "lookup-\(id)"
        case .covers(let id): "covers-\(id)"
        case .detect(let id, let side): "detect-\(id)-\(side)"
        }
    }
}

/// Edits a recording: the waveform of a side with its tracks, playback, splitting, and the track list.
struct AnalogEditorView: View {
    let recordingID: UUID
    @Binding var selection: Set<UUID>
    @Binding var sheet: AnalogSheet?
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.undoManager) private var undoManager
    @ViewState private var sideID: UUID?
    @ViewState private var controller = WaveformController()

    private var recording: AnalogRecording? { studio.recording(recordingID) }

    private var side: AnalogSide? {
        guard let recording else { return nil }
        return recording.sides.first { $0.id == sideID } ?? recording.sides.first
    }

    var body: some View {
        if let recording, let side {
            VStack(alignment: .leading, spacing: 14) {
                header(recording)
                if recording.sides.count > 1 {
                    Picker("Side", selection: Binding(get: { side.id }, set: { switchSide(to: $0) })) {
                        ForEach(recording.sides) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                WaveformPanel(recording: recording, side: side, selection: $selection, controller: controller,
                              playback: studio.playback)
                EditBar(recording: recording, side: side, selection: $selection, sheet: $sheet, controller: controller,
                        playback: studio.playback)
                TrackTable(recording: recording, side: side, selection: $selection, controller: controller)
            }
            .padding(24)
            .navigationTitle(recording.displayTitle)
            .task(id: side.id) { await studio.loadPeaks(recording.id, side: side.id) }
            .onDisappear { studio.playback.stop() }
        } else if let recording {
            ContentUnavailableView("No Sides", systemImage: recording.medium.symbol,
                                   description: Text("Record a side on the Vinyl & Tapes page to add it to “\(recording.displayTitle)”."))
        }
    }

    private func switchSide(to id: UUID) {
        studio.playback.stop()
        selection = []
        sideID = id
    }

    private func header(_ recording: AnalogRecording) -> some View {
        HStack(spacing: 14) {
            RecordingThumbnail(recording: recording, size: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.displayTitle).font(.title2.weight(.semibold)).lineLimit(1)
                Text(recording.albumArtist.isEmpty ? "Unknown Artist" : recording.albumArtist)
                    .foregroundStyle(.secondary).lineLimit(1)
                Text([recording.medium.label, recording.date.prefix(4).isEmpty ? nil : String(recording.date.prefix(4)),
                      "\(recording.trackCount) track\(recording.trackCount == 1 ? "" : "s")",
                      AnalogFormat.time(recording.duration)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let progress = studio.exporting[recording.id] {
                VStack(alignment: .trailing, spacing: 4) {
                    ProgressView(value: progress.fraction).frame(width: 180)
                    HStack {
                        Text(progress.message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Button("Cancel") { studio.cancelExport(recording.id) }.controlSize(.small)
                    }
                }
            } else if let exported = recording.exported, !recording.exportedFolder.isEmpty {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: recording.exportedFolder)])
                } label: {
                    Label("Exported \(exported.formatted(date: .abbreviated, time: .shortened))", systemImage: "checkmark.circle")
                }
                .buttonStyle(.link)
                .help("Show the exported files in Finder")
            }
        }
    }
}

// MARK: - Waveform

private struct WaveformPanel: View {
    let recording: AnalogRecording
    let side: AnalogSide
    @Binding var selection: Set<UUID>
    let controller: WaveformController
    @ObservedObject var playback: AnalogPlayback
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Group {
            if let peaks = studio.peaks[side.id] {
                WaveformEditor(
                    model: .init(peaks: peaks, duration: side.duration, tracks: side.tracks, numbers: recording.trackNumbers,
                                 selection: selection, playhead: playback.time, isPlaying: playback.playingSide == side.id),
                    controller: controller,
                    onSeek: { playback.seek($0, side: side.id) },
                    onSelect: { id, extend in
                        guard let id else { if !extend { selection = [] }; return }
                        if extend { selection.formSymmetricDifference([id]) } else { selection = [id] }
                    },
                    onMoveBoundary: { id, start, time in
                        studio.moveBoundary(recording.id, track: id, start: start, to: time, undo: undoManager)
                    },
                    onPlayPause: { togglePlayback() },
                    onPlayFrom: { time in
                        playback.play(recording.fileURL(side), side: side.id, from: time)
                    },
                    onDelete: {
                        if !selection.isEmpty { studio.removeTracks(recording.id, selection, undo: undoManager); selection = [] }
                    })
            } else {
                ProgressView("Reading the waveform…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minHeight: 200, idealHeight: 260, maxHeight: 320)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.6)))
    }

    private func togglePlayback() {
        if playback.playingSide == side.id {
            playback.pause()
        } else {
            playback.play(recording.fileURL(side), side: side.id, from: playback.time >= side.duration - 0.05 ? 0 : playback.time)
        }
    }
}

// MARK: - Edit bar

private struct EditBar: View {
    let recording: AnalogRecording
    let side: AnalogSide
    @Binding var selection: Set<UUID>
    @Binding var sheet: AnalogSheet?
    let controller: WaveformController
    let playback: AnalogPlayback
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.undoManager) private var undoManager

    private var selectedTracks: [AnalogTrack] { side.tracks.filter { selection.contains($0.id) } }

    var body: some View {
        // Only the parts that follow the playhead observe it; the rest of the bar does not redraw while playing.
        HStack(spacing: 10) {
            TransportControls(recording: recording, side: side, selection: $selection, controller: controller,
                              playback: playback)
            Spacer(minLength: 8)
            SplitButtons(recording: recording, side: side, selection: $selection, playback: playback)
            Menu {
                Button("Join with Next Track") {
                    if let first = selectedTracks.first { studio.joinWithNext(recording.id, track: first.id, undo: undoManager) }
                }
                .disabled(selectedTracks.count != 1 || selectedTracks.first?.id == side.tracks.last?.id)
                Button("Remove from Export", role: .destructive) {
                    studio.removeTracks(recording.id, selection, undo: undoManager)
                    selection = []
                }
                .disabled(selection.isEmpty)
                Divider()
                Button("Detect Tracks…") { sheet = .detect(recording.id, side: side.id) }
                Button("Play Selected Track") {
                    if let track = selectedTracks.first {
                        playback.play(recording.fileURL(side), side: side.id, from: track.start, until: track.end)
                    }
                }
                .disabled(selectedTracks.isEmpty)
            } label: {
                Label("Edit", systemImage: "ellipsis.circle")
            }
            .fixedSize()
            .help("More ways to edit the tracks")

            ControlGroup {
                Button { controller.zoomOut() } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                Button { controller.zoomToFit() } label: { Label("Show Whole Side", systemImage: "arrow.left.and.right") }
                Button { controller.zoomIn() } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            .help("Zoom the waveform; pinch or ⌘-scroll on the waveform works too")
        }
    }
}

private struct TransportControls: View {
    let recording: AnalogRecording
    let side: AnalogSide
    @Binding var selection: Set<UUID>
    let controller: WaveformController
    @ObservedObject var playback: AnalogPlayback

    private var isPlaying: Bool { playback.playingSide == side.id }

    var body: some View {
        ControlGroup {
            Button { jump(-1) } label: { Label("Previous Track", systemImage: "backward.end.fill") }
                .help("Go to the start of the previous track")
            Button { togglePlayback() } label: {
                Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
            }
            .help(isPlaying ? "Pause (Space)" : "Play from the playhead (Space)")
            Button { jump(1) } label: { Label("Next Track", systemImage: "forward.end.fill") }
                .help("Go to the start of the next track")
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        .fixedSize()

        Text("\(AnalogFormat.time(playback.time, tenths: true)) / \(AnalogFormat.time(side.duration))")
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(minWidth: 110, alignment: .leading)
    }

    private func togglePlayback() {
        if isPlaying {
            playback.pause()
        } else {
            playback.play(recording.fileURL(side), side: side.id, from: playback.time >= side.duration - 0.05 ? 0 : playback.time)
        }
    }

    private func jump(_ direction: Int) {
        let t = playback.time
        let starts = side.tracks.map(\.start)
        let target = direction < 0 ? starts.last { $0 < t - 1 } ?? 0 : starts.first { $0 > t + 0.05 }
        guard let target else { return }
        playback.seek(target, side: side.id)
        if let track = side.tracks.first(where: { $0.start == target }) {
            selection = [track.id]
            controller.reveal(track.start, track.end)
        }
    }
}

private struct SplitButtons: View {
    let recording: AnalogRecording
    let side: AnalogSide
    @Binding var selection: Set<UUID>
    @ObservedObject var playback: AnalogPlayback
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.undoManager) private var undoManager

    private var trackAtPlayhead: AnalogTrack? {
        side.tracks.first { $0.start <= playback.time && playback.time <= $0.end }
    }

    var body: some View {
        let inTrack = trackAtPlayhead != nil
        Button { split() } label: { Label("Split", systemImage: "scissors") }
            .help("Split the track at the playhead (⌘T)")
            .keyboardShortcut("t", modifiers: .command)
            .disabled(!inTrack && !side.tracks.isEmpty)
        Button { addTrack() } label: { Label("Add Track", systemImage: "plus.rectangle") }
            .help("Make the gap at the playhead a track")
            .disabled(inTrack || side.tracks.isEmpty)
    }

    private func split() {
        if let new = studio.split(recording.id, side: side.id, at: playback.time, undo: undoManager) { selection = [new] }
    }

    private func addTrack() {
        if let new = studio.addTrack(recording.id, side: side.id, at: playback.time, undo: undoManager) { selection = [new] }
    }
}

// MARK: - Track list

private struct TrackTable: View {
    let recording: AnalogRecording
    let side: AnalogSide
    @Binding var selection: Set<UUID>
    let controller: WaveformController
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let numbers = recording.trackNumbers
        Table(side.tracks, selection: $selection) {
            TableColumn("#") { track in
                Text("\(numbers[track.id] ?? 0)").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(28)
            TableColumn("Title") { track in
                CommitTextField("Title", value: track.title) { value in
                    edit(track.id, "Rename Track") { $0.title = value }
                }
                .textFieldStyle(.plain)
            }
            TableColumn("Artist") { track in
                CommitTextField(recording.albumArtist.isEmpty ? "Artist" : recording.albumArtist, value: track.artist) { value in
                    edit(track.id, "Change Artist") { $0.artist = value }
                }
                .textFieldStyle(.plain)
            }
            TableColumn("Start") { track in
                Text(AnalogFormat.time(track.start, tenths: true)).monospacedDigit()
            }
            .width(70)
            TableColumn("Length") { track in
                Text(AnalogFormat.time(track.duration)).monospacedDigit()
            }
            .width(60)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("Play") {
                if let track = side.tracks.first(where: { ids.contains($0.id) }) {
                    studio.playback.play(recording.fileURL(side), side: side.id, from: track.start, until: track.end)
                }
            }
            Button("Join with Next Track") {
                if let id = ids.first { studio.joinWithNext(recording.id, track: id, undo: undoManager) }
            }
            .disabled(ids.count != 1 || ids.first == side.tracks.last?.id)
            Divider()
            Button("Remove from Export", role: .destructive) {
                studio.removeTracks(recording.id, ids, undo: undoManager)
                selection.subtract(ids)
            }
        } primaryAction: { ids in
            if let track = side.tracks.first(where: { ids.contains($0.id) }) {
                studio.playback.play(recording.fileURL(side), side: side.id, from: track.start, until: track.end)
            }
        }
        .onChange(of: selection) { _, ids in
            let tracks = side.tracks.filter { ids.contains($0.id) }
            if let first = tracks.first, let last = tracks.last {
                controller.reveal(first.start, last.end)
                // Selecting in the list moves the playhead to the track; a click into the waveform has placed it already.
                let time = studio.playback.time
                if !studio.playback.isPlaying, !(first.start...last.end).contains(time) {
                    studio.playback.seek(first.start, side: side.id)
                }
            }
        }
        .overlay {
            if side.tracks.isEmpty {
                ContentUnavailableView("No Tracks", systemImage: "scissors",
                                       description: Text("Use Detect Tracks or split the side at the playhead (⌘T)."))
            }
        }
        .frame(minHeight: 160)
    }

    private func edit(_ trackID: UUID, _ action: String, _ change: @escaping (inout AnalogTrack) -> Void) {
        studio.update(recording.id, undo: undoManager, action: action) { recording in
            for s in recording.sides.indices {
                if let t = recording.sides[s].tracks.firstIndex(where: { $0.id == trackID }) { change(&recording.sides[s].tracks[t]) }
            }
        }
    }
}

// MARK: - Track detection

struct DetectTracksSheet: View {
    let recordingID: UUID
    let sideID: UUID
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager
    @ViewState private var settings = TrackDetector.Settings()
    @ViewState private var automatic: Float = -45

    private var preview: Int {
        guard let peaks = studio.peaks[sideID] else { return 0 }
        return TrackDetector.detect(peaks, settings: settings).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Detect Tracks").font(.headline)
            Text("Songs are separated by quiet gaps. The tracks of this side are replaced; titles you entered stay with the tracks in order. You can undo this.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                LabeledContent("Gap is quieter than") {
                    HStack {
                        Slider(value: $settings.threshold, in: -70 ... -20, step: 1)
                            .frame(width: 200)
                            .accessibilityLabel("Threshold")
                        Text("\(Int(settings.threshold)) dB").monospacedDigit().frame(width: 52, alignment: .trailing)
                        Button("Automatic") { settings.threshold = automatic }
                            .help("A threshold just above the noise floor of this side: \(Int(automatic)) dB")
                    }
                }
                LabeledContent("Gaps last at least") {
                    Stepper(value: $settings.minimumGap, in: 0.3...10, step: 0.1) {
                        Text("\(settings.minimumGap.formatted(.number.precision(.fractionLength(1)))) seconds").monospacedDigit()
                    }
                }
                LabeledContent("Tracks last at least") {
                    Stepper(value: $settings.minimumTrack, in: 5...300, step: 5) {
                        Text("\(Int(settings.minimumTrack)) seconds").monospacedDigit()
                    }
                }
            }
            .formStyle(.columns)
            Text("\(preview) track\(preview == 1 ? "" : "s") found with these settings.")
                .font(.callout)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Detect") {
                    _ = studio.detectTracks(recordingID, side: sideID, settings: settings, undo: undoManager)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if let peaks = studio.peaks[sideID] {
                automatic = TrackDetector.suggestedThreshold(peaks.rms)
                settings.threshold = automatic
            }
        }
    }
}
