import SwiftUI
import UniformTypeIdentifiers

/// Inspector of a recording: album tags, cover, the selected track's tags, export settings and the recorded sides.
struct AnalogInspector: View {
    let recordingID: UUID
    let selection: Set<UUID>
    @Binding var sheet: AnalogSheet?
    @EnvironmentObject var studio: AnalogStudio
    @EnvironmentObject var tools: ToolManager
    @Environment(\.undoManager) private var undoManager
    @ViewState private var confirmRemoveSide: AnalogSide?

    var body: some View {
        if let recording = studio.recording(recordingID) {
            Form {
                coverSection(recording)
                albumSection(recording)
                if let track = selectedTrack(recording) {
                    trackSection(recording, track)
                }
                exportSection(recording)
                sidesSection(recording)
            }
            .formStyle(.grouped)
            .confirmationDialog("Move \(confirmRemoveSide?.name ?? "this side") to the Trash?",
                                isPresented: Binding(get: { confirmRemoveSide != nil }, set: { if !$0 { confirmRemoveSide = nil } }),
                                presenting: confirmRemoveSide) { side in
                Button("Move to Trash", role: .destructive) { studio.removeSide(recordingID, side: side.id) }
            } message: { side in
                Text("The audio of \(side.name) and its \(side.tracks.count) tracks are removed from the recording.")
            }
        }
    }

    private func selectedTrack(_ recording: AnalogRecording) -> AnalogTrack? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return recording.sides.flatMap(\.tracks).first { $0.id == id }
    }

    // MARK: Sections

    private func coverSection(_ recording: AnalogRecording) -> some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if let cover = recording.cover {
                        CoverArtwork(cover: cover, points: 96) { image in
                            image.resizable().interpolation(.high).scaledToFit()
                        } placeholder: { _ in Rectangle().fill(.quaternary) }
                    } else {
                        RecordingThumbnail(recording: recording, size: 96)
                    }
                }
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    Button("Choose Image…") { chooseCover() }
                    Button("Find Cover…") { sheet = .covers(recordingID) }
                        .disabled(recording.album.isEmpty && recording.musicBrainzReleaseID.isEmpty)
                    if recording.cover != nil {
                        Button("Remove", role: .destructive) {
                            studio.update(recordingID, undo: undoManager, action: "Remove Cover") { $0.cover = nil }
                        }
                    }
                    if let cover = recording.cover {
                        Text("\(cover.width) × \(cover.height) px").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.link)
            }
        } header: {
            Text("Cover")
        }
    }

    private func albumSection(_ recording: AnalogRecording) -> some View {
        Section("Album") {
            field("Album", recording.album) { r, v in r.album = v }
            field("Album Artist", recording.albumArtist) { r, v in r.albumArtist = v }
            field("Year", recording.date) { r, v in r.date = v }
            field("Genre", recording.genre) { r, v in r.genre = v }
            field("Label", recording.label) { r, v in r.label = v }
            field("Catalog No.", recording.catalogNumber) { r, v in r.catalogNumber = v }
            field("Comment", recording.comment) { r, v in r.comment = v }
            Picker("Medium", selection: Binding(get: { recording.medium }, set: { value in
                studio.update(recordingID, undo: undoManager, action: "Change Medium") { $0.medium = value }
            })) {
                ForEach(AnalogMedium.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Compilation", isOn: Binding(get: { recording.compilation }, set: { value in
                studio.update(recordingID, undo: undoManager, action: "Change Compilation") { $0.compilation = value }
            }))
            Button("Look Up on MusicBrainz…") { sheet = .lookup(recordingID) }
        }
    }

    private func trackSection(_ recording: AnalogRecording, _ track: AnalogTrack) -> some View {
        Section("Track \(recording.trackNumbers[track.id] ?? 0)") {
            trackField("Title", track.title, track.id) { $0.title = $1 }
            trackField("Artist", track.artist, track.id, prompt: recording.albumArtist) { $0.artist = $1 }
            trackField("Composer", track.composer, track.id) { $0.composer = $1 }
            LabeledContent("Range") {
                Text("\(AnalogFormat.time(track.start, tenths: true)) – \(AnalogFormat.time(track.end, tenths: true))")
                    .monospacedDigit()
            }
        }
    }

    private func exportSection(_ recording: AnalogRecording) -> some View {
        let options = recording.export
        let hasFFmpeg = Tools.ffmpeg(studio.config) != nil
        let lossless = [.flac, .alac, .wav].contains(options.format)
        return Section {
            Picker("Format", selection: exportBinding(\.format)) {
                ForEach(AudioFormat.allCases) { Text($0.label).tag($0) }
            }
            if lossless {
                Picker("Bit Depth", selection: exportBinding(\.bitDepth)) {
                    Text("16-bit (CD quality)").tag(16)
                    Text("24-bit").tag(24)
                }
            }
            Picker("Sample Rate", selection: exportBinding(\.sampleRate)) {
                Text("As Recorded").tag(0.0)
                ForEach(AnalogFormat.standardRates.filter { $0 <= 96_000 }, id: \.self) {
                    Text(AnalogFormat.rateLabel($0)).tag($0)
                }
            }
            Toggle("Normalize", isOn: exportBinding(\.normalize))
            if options.normalize {
                Picker("Loudest Peak", selection: exportBinding(\.normalizeTarget)) {
                    ForEach([-0.3, -1.0, -2.0, -3.0], id: \.self) { Text("\($0.formatted()) dB").tag($0) }
                }
            }
            Picker("Fade In", selection: exportBinding(\.fadeIn)) { fadeChoices }
            Picker("Fade Out", selection: exportBinding(\.fadeOut)) { fadeChoices }
            Toggle("Remove Clicks and Crackle", isOn: exportBinding(\.removeClicks)).disabled(!hasFFmpeg)
            Toggle("Remove Rumble (below 20 Hz)", isOn: exportBinding(\.rumbleFilter)).disabled(!hasFFmpeg)
            Toggle("Reduce Tape Hiss", isOn: exportBinding(\.reduceHiss)).disabled(!hasFFmpeg)
        } header: {
            Text("Export")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Songs are saved to your music folder with the folder and file patterns from Settings › Audio. Normalizing uses one gain for all songs, so their loudness stays as on the record.")
                if !hasFFmpeg {
                    Text("Install FFmpeg on the Tools page to remove clicks, rumble and hiss, and to export MP3.")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var fadeChoices: some View {
        Text("None").tag(0.0)
        Text("0.1 s").tag(0.1)
        Text("0.5 s").tag(0.5)
        Text("1 s").tag(1.0)
        Text("2 s").tag(2.0)
        Text("5 s").tag(5.0)
    }

    private func sidesSection(_ recording: AnalogRecording) -> some View {
        Section("Recorded") {
            ForEach(recording.sides) { side in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(side.name).font(.headline)
                        Spacer()
                        Text(AnalogFormat.time(side.duration)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(side.formatSummary).font(.caption).foregroundStyle(.secondary)
                    if !side.source.isEmpty {
                        Text(side.source).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text(side.recorded.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                .contextMenu {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([recording.fileURL(side)]) }
                    Button("Move to Trash…", role: .destructive) { confirmRemoveSide = side }
                        .disabled(studio.isRecording)
                }
            }
            Button("Record \(recording.medium.sideName(recording.sides.count))…") {
                studio.appendTarget = recordingID
                studio.openRecorder = true
            }
            .disabled(studio.isRecording)
        }
    }

    // MARK: Helpers

    private func field(_ title: String, _ value: String, _ set: @escaping (inout AnalogRecording, String) -> Void) -> some View {
        CommitTextField(title, value: value) { new in
            studio.update(recordingID, undo: undoManager, action: "Change \(title)") { set(&$0, new) }
        }
    }

    private func trackField(_ title: String, _ value: String, _ trackID: UUID, prompt: String = "",
                            _ set: @escaping (inout AnalogTrack, String) -> Void) -> some View {
        CommitTextField(title, value: value) { new in
            studio.update(recordingID, undo: undoManager, action: "Change \(title)") { recording in
                for s in recording.sides.indices {
                    if let t = recording.sides[s].tracks.firstIndex(where: { $0.id == trackID }) {
                        set(&recording.sides[s].tracks[t], new)
                    }
                }
            }
        }
        .help(prompt.isEmpty ? "" : "Empty means \(prompt)")
    }

    private func exportBinding<Value>(_ keyPath: WritableKeyPath<AnalogExportOptions, Value>) -> Binding<Value> {
        Binding(get: { studio.recording(recordingID)?.export[keyPath: keyPath] ?? AnalogExportOptions()[keyPath: keyPath] },
                set: { value in studio.update(recordingID) { $0.export[keyPath: keyPath] = value } })
    }

    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Use as Cover"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try studio.setCover(fromFile: url, for: recordingID)
        } catch {
            studio.notice = error.localizedDescription
        }
    }
}

// MARK: - MusicBrainz

/// Finds the release on MusicBrainz and takes over its tags; songs are assigned to the tracks in order.
struct AnalogLookupSheet: View {
    let recordingID: UUID
    @EnvironmentObject var studio: AnalogStudio
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager
    @ViewState private var query = ""
    @ViewState private var results: [AudioRelease] = []
    @ViewState private var searching = false
    @ViewState private var searched = ""       // the query the results belong to
    @ViewState private var searchTask: Task<Void, Never>?
    @ViewState private var error: String?
    @ViewState private var release: AudioRelease?
    @ViewState private var loading: String?
    @ViewState private var useCover = true
    @ViewState private var applying = false

    private var recording: AnalogRecording? { studio.recording(recordingID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let release {
                confirmStep(release)
            } else {
                searchStep
            }
        }
        .padding()
        .frame(width: 720, height: 540)
        .onAppear(perform: prefill)
    }

    private var searchStep: some View {
        Group {
            Text("Look Up on MusicBrainz").font(.headline)
            HStack {
                TextField("Artist and album, or a MusicBrainz release link", text: $query).onSubmit(search)
                Button("Search", action: search).keyboardShortcut(.defaultAction).disabled(query.isEmpty || searching)
            }
            Text("Editions on \(recording?.medium.shortLabel.lowercased() ?? "vinyl") are listed first.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            List(results) { release in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(release.artist) – \(release.title)").bold()
                        Text(release.editionSummary.isEmpty ? "No edition details" : release.editionSummary)
                            .font(.callout).foregroundStyle(.secondary)
                        Text("\(release.trackCount) tracks").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if loading == release.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Choose") { choose(release) }.disabled(loading != nil)
                    }
                }
                .padding(.vertical, 2)
            }
            .overlay {
                if searching { ProgressView() }
                else if results.isEmpty, !searched.isEmpty { ContentUnavailableView.search(text: searched) }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func confirmStep(_ release: AudioRelease) -> some View {
        let media = release.discTracks.isEmpty ? [release.discNumber: release.tracks] : release.discTracks
        let titles = media.keys.sorted().flatMap { media[$0] ?? [] }
        let tracks = recording?.sides.flatMap { side in side.tracks.map { (side.name, $0) } } ?? []
        return Group {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(release.artist) – \(release.title)").font(.headline)
                Text(release.editionSummary).font(.callout).foregroundStyle(.secondary)
            }
            if titles.count != tracks.count {
                Label("The release has \(titles.count) songs, the recording \(tracks.count) tracks. Titles are assigned in order; split or join tracks so they match.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.orange.asText).font(.callout)
            }
            List(Array(tracks.enumerated()), id: \.element.1.id) { index, item in
                HStack {
                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
                    Text(item.0).font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Text(AnalogFormat.time(item.1.duration)).monospacedDigit().foregroundStyle(.secondary).frame(width: 44)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    if index < titles.count {
                        Text(titles[index].title).lineLimit(1)
                        Spacer()
                        Text(titles[index].length > 0 ? AnalogFormat.time(Double(titles[index].length)) : "")
                            .monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Text("No song").foregroundStyle(.secondary)
                    }
                }
            }
            Toggle("Use the best cover of this release", isOn: $useCover)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Back") { self.release = nil; error = nil }.disabled(applying)
                Spacer()
                if applying { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { apply(release) }.keyboardShortcut(.defaultAction).disabled(applying)
            }
        }
    }

    private func prefill() {
        guard let recording else { return }
        if !recording.musicBrainzReleaseID.isEmpty {
            query = "https://musicbrainz.org/release/\(recording.musicBrainzReleaseID)"
        } else {
            query = [recording.albumArtist, recording.album].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if !query.isEmpty { search() }
    }

    private func search() {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty, let recording else { return }
        searching = true
        error = nil
        let medium = recording.medium
        searchTask?.cancel()
        searchTask = Task {
            do {
                let found = try await Metadata.searchReleasesForFiles(query, trackCount: recording.trackCount)
                guard !Task.isCancelled else { return }
                // Editions on the same medium first, keeping MusicBrainz's order otherwise.
                results = found.enumerated().sorted { a, b in
                    let ma = Self.matches(a.element.format, medium), mb = Self.matches(b.element.format, medium)
                    return ma != mb ? ma : a.offset < b.offset
                }.map(\.element)
                searched = query
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                searched = ""
            }
            searching = false
        }
    }

    static func matches(_ format: String, _ medium: AnalogMedium) -> Bool {
        switch medium {
        case .lp, .single: format.localizedCaseInsensitiveContains("vinyl")
        case .shellac: format.localizedCaseInsensitiveContains("shellac")
        case .cassette: format.localizedCaseInsensitiveContains("cassette")
        case .reel: format.localizedCaseInsensitiveContains("reel")
        case .other: false
        }
    }

    private func choose(_ summary: AudioRelease) {
        loading = summary.id
        error = nil
        Task {
            do {
                release = summary.isComplete && !summary.discTracks.isEmpty
                    ? summary : try await Metadata.release(id: summary.id, trackCount: recording?.trackCount ?? 0)
                useCover = release?.hasFrontCover == true || studio.config.audioCoverFromAppleMusic
            } catch {
                self.error = error.localizedDescription
            }
            loading = nil
        }
    }

    private func apply(_ release: AudioRelease) {
        applying = true
        Task {
            studio.apply(release, to: recordingID, undo: undoManager)
            if useCover, !(await studio.useBestCover(of: release, for: recordingID)) {
                error = "Tags were taken over, but no cover was found."
                applying = false
                return
            }
            applying = false
            dismiss()
        }
    }
}
