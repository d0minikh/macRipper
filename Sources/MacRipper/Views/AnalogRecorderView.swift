import SwiftUI

/// The recorder: choose interface, input and format, set the level, record sides of records and tapes.
struct AnalogRecorderView: View {
    @Binding var selection: SidebarItem?
    @EnvironmentObject var studio: AnalogStudio
    @EnvironmentObject var configStore: ConfigStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if studio.permissionDenied {
                    PermissionCard()
                }
                VStack(alignment: .leading, spacing: 12) {
                    SectionTitle("Input")
                    InputCard()
                }
                VStack(alignment: .leading, spacing: 12) {
                    SectionTitle("Recording")
                    RecordCard()
                }
                VStack(alignment: .leading, spacing: 12) {
                    SectionTitle("Recordings")
                    RecordingsList(selection: $selection)
                }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Vinyl & Tapes")
        .onAppear { studio.startMetering() }
        .onDisappear { studio.stopMetering() }
    }
}

/// Card background shared by the recorder's sections, matching the drive cards.
private struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator.opacity(0.6)))
    }
}

extension View {
    fileprivate func card() -> some View { modifier(CardBackground()) }
}

private struct PermissionCard: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mic.slash.fill").font(.title2).foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 6) {
                Text("MacRipper may not use audio inputs").font(.headline)
                Text("Recording from an audio interface needs the same permission as a microphone. Turn on MacRipper under Privacy & Security › Microphone, then come back to this page.")
                    .foregroundStyle(.secondary)
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .card()
    }
}

// MARK: - Input

private struct InputCard: View {
    @EnvironmentObject var studio: AnalogStudio
    @EnvironmentObject var configStore: ConfigStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let device = studio.selectedDevice {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        label("Interface")
                        VStack(alignment: .leading, spacing: 3) {
                            Picker("Interface", selection: Binding(get: { device.uid }, set: { studio.selectDevice($0) })) {
                                ForEach(studio.devices) { Text($0.name).tag($0.uid) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Text(device.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !device.sources.isEmpty {
                        GridRow {
                            label("Source")
                            Picker("Source", selection: Binding(get: { device.currentSource ?? device.sources[0].id },
                                                                set: { studio.setSource($0) })) {
                                ForEach(device.sources) { Text($0.name).tag($0.id) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    GridRow {
                        label("Inputs")
                        Picker("Inputs", selection: Binding(get: { currentChannels(device) }, set: { studio.setChannels($0) })) {
                            ForEach(device.channelChoices) { Text($0.label).tag($0.channels) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    GridRow {
                        label("Format")
                        HStack(spacing: 8) {
                            Picker("Sample rate", selection: Binding(get: { studio.preferredRate(device) },
                                                                     set: { studio.setSampleRate($0) })) {
                                ForEach(device.sampleRates.isEmpty ? AnalogFormat.standardRates : device.sampleRates, id: \.self) {
                                    Text(AnalogFormat.rateLabel($0)).tag($0)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Picker("Bit depth", selection: Binding(
                                get: { studio.preferredBitDepth(device, rate: studio.preferredRate(device)) },
                                set: { studio.setBitDepth($0) })) {
                                ForEach(device.bitDepths(at: studio.preferredRate(device)), id: \.self) {
                                    Text(AnalogFormat.bitLabel($0)).tag($0)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Text(sizeText(device)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if device.hasGain, let gain = studio.gain {
                        GridRow {
                            label("Input Level")
                            HStack {
                                Image(systemName: "speaker.fill").foregroundStyle(.secondary).font(.caption)
                                Slider(value: Binding(get: { Double(gain) }, set: { studio.setGain(Float($0)) }), in: 0...1)
                                    .frame(maxWidth: 260)
                                    .accessibilityLabel("Input level")
                                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                }
                .disabled(studio.isRecording)

                Divider()
                LevelMeters(meters: studio.meters, channelNames: meterNames(device))
                if let error = studio.meterError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange.asText)
                        .font(.callout)
                }
                if let note = studio.formatNote {
                    Label(note, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                HStack {
                    Toggle("Listen through the Mac’s output", isOn: Binding(get: { configStore.config.analogMonitor },
                                                                            set: { studio.setMonitor($0) }))
                        .disabled(studio.isRecording)
                    Spacer()
                    if device.hasGain == false {
                        Text("Set the level with the gain control of your interface or amplifier.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if configStore.config.analogMonitor, device.transport == "Built-in" {
                    Label("Use headphones: the Mac’s speakers would feed back into the microphone.", systemImage: "headphones")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView("No Audio Input", systemImage: "waveform.badge.mic",
                                       description: Text("Connect an audio interface or a USB turntable or cassette deck. A phono turntable needs a phono preamp in front of a line input."))
                    .frame(maxWidth: .infinity)
            }
        }
        .card()
    }

    private func label(_ text: String) -> some View {
        Text("\(text):").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
    }

    private func currentChannels(_ device: AudioInputDevice) -> [Int] { studio.usedChannels(device) }

    private func meterNames(_ device: AudioInputDevice) -> [String] {
        let channels = currentChannels(device)
        return channels.count == 2 ? ["L", "R"] : ["M"]
    }

    private func sizeText(_ device: AudioInputDevice) -> String {
        let rate = studio.preferredRate(device)
        let bits = studio.preferredBitDepth(device, rate: rate)
        let perMinute = AnalogFormat.bytesPerSecond(rate: rate, bits: bits, channels: currentChannels(device).count) * 60
        return "\(Int64(perMinute).formatted(.byteCount(style: .file))) per minute"
    }
}

/// Peak meters from -60 to 0 dBFS with a peak hold line and clip lights, like the ones in Logic and Audio Hijack.
struct LevelMeters: View {
    @ObservedObject var meters: RecorderMeters
    let channelNames: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(channelNames.enumerated()), id: \.offset) { index, name in
                HStack(spacing: 8) {
                    Text(name).font(.caption.monospaced()).foregroundStyle(.secondary).frame(width: 14)
                    MeterBar(peak: value(meters.levels.peak, index), rms: value(meters.levels.rms, index),
                             hold: value(meters.hold, index))
                        .frame(height: 10)
                    Circle()
                        .fill(index < meters.clipped.count && meters.clipped[index] ? Color.red : Color.secondary.opacity(0.25))
                        .frame(width: 10, height: 10)
                        .help("Lights up when the input clipped. Click to reset.")
                        .onTapGesture { meters.resetClip() }
                }
            }
            HStack(spacing: 0) {
                Spacer().frame(width: 22)
                GeometryReader { geo in
                    ForEach([-60, -48, -36, -24, -18, -12, -6, -3, 0], id: \.self) { db in
                        Text("\(db)")
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .position(x: MeterBar.position(Float(db)) * geo.size.width, y: 6)
                    }
                }
                .frame(height: 12)
                Spacer().frame(width: 18)
            }
            if meters.clipped.contains(true) {
                Label("The input clipped. Lower the level until the loudest passages stay below 0 dB.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Input level")
        .accessibilityValue(channelNames.indices.map {
            "\(channelNames[$0]) \(Int(AnalogFormat.decibels(value(meters.levels.peak, $0)).rounded())) dB"
        }.joined(separator: ", "))
    }

    private func value(_ values: [Float], _ index: Int) -> Float { index < values.count ? values[index] : 0 }
}

private struct MeterBar: View {
    let peak: Float
    let rms: Float
    let hold: Float

    /// Position on the meter for a level in dBFS, from -60 (0) to 0 (1).
    static func position(_ db: Float) -> CGFloat { CGFloat(max(0, min(1, (db + 60) / 60))) }
    static func position(linear: Float) -> CGFloat { position(AnalogFormat.decibels(linear)) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                LinearGradient(stops: [
                    .init(color: .green, location: 0),
                    .init(color: .green, location: Self.position(-12)),
                    .init(color: .yellow, location: Self.position(-6)),
                    .init(color: .orange, location: Self.position(-3)),
                    .init(color: .red, location: 1),
                ], startPoint: .leading, endPoint: .trailing)
                .mask(alignment: .leading) {
                    Rectangle().frame(width: width * Self.position(linear: peak))
                }
                .opacity(0.55)
                LinearGradient(colors: [.green, .green], startPoint: .leading, endPoint: .trailing)
                    .mask(alignment: .leading) { Rectangle().frame(width: width * Self.position(linear: rms)) }
                    .opacity(0.7)
                Rectangle()
                    .fill(hold >= 0.999 ? Color.red : Color.primary.opacity(0.8))
                    .frame(width: 2)
                    .offset(x: max(0, width * Self.position(linear: hold) - 2))
                    .opacity(hold > 0.001 ? 1 : 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }
}

// MARK: - Recording

private struct RecordCard: View {
    @EnvironmentObject var studio: AnalogStudio
    @EnvironmentObject var configStore: ConfigStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    label("Record Into")
                    Picker("Record into", selection: $studio.appendTarget) {
                        Text("New Recording").tag(UUID?.none)
                        if !studio.recordings.isEmpty {
                            Divider()
                            ForEach(studio.sortedRecordings) { recording in
                                Text("\(recording.displayTitle) – as \(recording.medium.sideName(recording.sides.count))")
                                    .tag(UUID?.some(recording.id))
                            }
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if studio.appendTarget == nil {
                    GridRow {
                        label("Medium")
                        Picker("Medium", selection: $configStore.config.analogMedium) {
                            ForEach(AnalogMedium.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    GridRow {
                        label("Title")
                        TextField("Album title (optional)", text: $studio.newTitle)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 320)
                    }
                }
                GridRow {
                    label("Stop")
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Automatically at the end of a side", isOn: Binding(
                            get: { configStore.config.analogAutoStopSeconds > 0 },
                            set: { configStore.config.analogAutoStopSeconds = $0 ? 30 : 0 }))
                        if configStore.config.analogAutoStopSeconds > 0 {
                            HStack(spacing: 6) {
                                Text("after")
                                // A second or two would stop at every quiet passage.
                                TextField("Seconds", value: $configStore.config.analogAutoStopSeconds.clamped(to: 5...300),
                                          format: .number)
                                    .frame(width: 44)
                                    .multilineTextAlignment(.trailing)
                                    .textFieldStyle(.roundedBorder)
                                Stepper("Seconds", value: $configStore.config.analogAutoStopSeconds, in: 5...300, step: 5)
                                    .labelsHidden()
                                Text("seconds of silence")
                            }
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(studio.isRecording)

            Divider()
            TransportRow(meters: studio.meters)
            LiveWaveform(meters: studio.meters)
                .frame(height: 64)
                .opacity(studio.isRecording ? 1 : 0.35)
        }
        .card()
    }

    private func label(_ text: String) -> some View {
        Text("\(text):").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
    }
}

private struct TransportRow: View {
    @ObservedObject var meters: RecorderMeters
    @EnvironmentObject var studio: AnalogStudio
    /// Bytes free on the recordings volume; asked every few seconds, not on every meter update.
    @ViewState private var freeBytes: Int64?

    var body: some View {
        HStack(spacing: 14) {
            if studio.isRecording {
                Button { studio.stopRecording() } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 40)).foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .help("Stop recording and open the recording in the editor")
                .accessibilityLabel("Stop Recording")
                Button { studio.togglePause() } label: {
                    Image(systemName: studio.state == .paused ? "record.circle" : "pause.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(studio.state == .paused ? .red : .primary)
                }
                .buttonStyle(.plain)
                .help(studio.state == .paused ? "Continue recording" : "Pause recording")
                .accessibilityLabel(studio.state == .paused ? "Resume" : "Pause")
            } else {
                Button { studio.startRecording() } label: {
                    Image(systemName: "record.circle.fill").font(.system(size: 40)).foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .disabled(studio.state != .metering)
                .help("Start recording")
                .accessibilityLabel("Record")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(AnalogFormat.time(meters.seconds, tenths: true))
                    .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let free = freeTime {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(free).font(.callout.monospacedDigit())
                    Text("of recording time left on disk").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                freeBytes = Self.availableBytes(at: studio.recordingsRoot)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private var status: String {
        switch studio.state {
        case .recording: "Recording"
        case .paused: "Paused"
        case .metering: "Ready – start the record or tape, then press Record"
        case .idle:
            if studio.selectedDevice == nil { "No input" }
            else if studio.permissionDenied { "No access to audio inputs" }
            else if studio.meterError != nil { "The input could not be opened" }
            else { "Opening the input…" }
        }
    }

    static func availableBytes(at folder: URL) -> Int64? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private var freeTime: String? {
        guard let bytes = freeBytes, let device = studio.selectedDevice else { return nil }
        let rate = studio.preferredRate(device)
        let perSecond = AnalogFormat.bytesPerSecond(rate: rate, bits: studio.preferredBitDepth(device, rate: rate),
                                                    channels: studio.usedChannels(device).count)
        guard perSecond > 0 else { return nil }
        let hours = Double(bytes) / perSecond / 3600
        return hours >= 1 ? "\(Int(hours)) h" : "\(Int(hours * 60)) min"
    }
}

/// The last minute of the running recording.
private struct LiveWaveform: View {
    @ObservedObject var meters: RecorderMeters

    var body: some View {
        Canvas { context, size in
            let peaks = meters.peaks
            let shown = Int(size.width)
            // One column per 100 ms, so a minute fills a typical card.
            let perColumn = 10
            let columns = min(shown, peaks.count / perColumn + 1)
            let mid = size.height / 2
            var path = Path()
            for column in 0..<columns {
                let end = peaks.count - (columns - 1 - column) * perColumn
                let start = max(0, end - perColumn)
                guard end > start else { continue }
                let value = peaks[start..<end].max() ?? 0
                let h = max(0.5, CGFloat(min(1, value)) * mid)
                let x = size.width - CGFloat(columns - column) + 0.5
                path.move(to: CGPoint(x: x, y: mid - h))
                path.addLine(to: CGPoint(x: x, y: mid + h))
            }
            context.stroke(path, with: .color(.red.opacity(0.8)), lineWidth: 1)
            var line = Path()
            line.move(to: CGPoint(x: 0, y: mid))
            line.addLine(to: CGPoint(x: size.width, y: mid))
            context.stroke(line, with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

// MARK: - Recordings

private struct RecordingsList: View {
    @Binding var selection: SidebarItem?
    @EnvironmentObject var studio: AnalogStudio

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if studio.recordings.isEmpty {
                Text("Recorded sides show up here. You can also import recordings made with other apps.")
                    .foregroundStyle(.secondary)
            }
            ForEach(studio.sortedRecordings) { recording in
                Button { selection = .recording(recording.id) } label: {
                    HStack(spacing: 12) {
                        RecordingThumbnail(recording: recording, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(recording.displayTitle).font(.headline).lineLimit(1)
                            Text(RecordingRow.subtitle(recording)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(recording.created.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
            if let importing = studio.importing {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: importing.fraction)
                    Text(importing.message).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: 320)
            } else {
                Button("Import Audio Files…") { studio.chooseAndImport() }
            }
        }
    }
}

/// Sidebar row of a recording.
struct RecordingRow: View {
    let recording: AnalogRecording
    @EnvironmentObject var studio: AnalogStudio

    static func subtitle(_ recording: AnalogRecording) -> String {
        var parts: [String] = []
        if !recording.albumArtist.isEmpty { parts.append(recording.albumArtist) }
        parts.append(recording.medium.shortLabel)
        parts.append("\(recording.sides.count) side\(recording.sides.count == 1 ? "" : "s")")
        parts.append(AnalogFormat.time(recording.duration))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            RecordingThumbnail(recording: recording, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(recording.displayTitle).lineLimit(1)
                if let progress = studio.exporting[recording.id] {
                    ProgressView(value: progress.fraction).progressViewStyle(.linear).controlSize(.mini)
                    Text("Exporting").font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(Self.subtitle(recording)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct RecordingThumbnail: View {
    let recording: AnalogRecording
    let size: CGFloat

    var body: some View {
        Group {
            if let cover = recording.cover {
                CoverArtwork(cover: cover, points: size) { image in
                    image.resizable().interpolation(.high).scaledToFill()
                } placeholder: { loading in
                    if loading { Rectangle().fill(.quaternary) } else { symbol }
                }
            } else {
                symbol
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18))
        .accessibilityHidden(true)
    }

    private var symbol: some View {
        Image(systemName: recording.medium.symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.orange.gradient)
    }
}
