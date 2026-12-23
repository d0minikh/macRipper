import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var store: ConfigStore
    @ViewState private var tab = Self.initialTab

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            VideoSettings().tabItem { Label("Video", systemImage: "film") }.tag("video")
            AudioSettings().tabItem { Label("Audio & Data", systemImage: "music.note") }.tag("audio")
            MetadataSettings().tabItem { Label("Metadata", systemImage: "magnifyingglass") }.tag("metadata")
            NotificationSettings().tabItem { Label("Notifications", systemImage: "bell") }.tag("notifications")
            AdvancedSettings().tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }.tag("advanced")
        }
        .frame(width: 640, height: Self.height)
        // Content scrolls under a solid bar behind the tabs, so it never runs into them. The toolbar background that
        // AppKit fades in while the pointer is over the toolbar stays off, so the bar keeps its color.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .background(NoInitialFocus(tab: tab))
    }

    private static var initialTab: String {
        #if DEBUG
        ProcessInfo.processInfo.environment["MACRIPPER_SETTINGS_TAB"] ?? "general"
        #else
        "general"
        #endif
    }

    private static var height: CGFloat {
        #if DEBUG
        Double(ProcessInfo.processInfo.environment["MACRIPPER_SETTINGS_HEIGHT"] ?? "").map { CGFloat($0) } ?? 600
        #else
        600
        #endif
    }
}

/// AppKit puts the keyboard focus into the first text field of a tab, which then shows up selected.
/// Like Apple's settings, nothing is focused until you click a field.
private struct NoInitialFocus: NSViewRepresentable {
    let tab: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window, window.firstResponder is NSTextView else { return }
            window.makeFirstResponder(nil)
        }
    }
}

/// Shown above the fields for keys and tokens while the Keychain does not cooperate.
private struct KeychainNotice: View {
    @EnvironmentObject var store: ConfigStore

    var body: some View {
        if let problem = store.keychainProblem {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(problem == .reading
                         ? "macRipper could not read its keys and tokens from the Keychain. What you enter now is only kept until you quit."
                         : "macRipper could not save its keys and tokens in the Keychain.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try Again") {
                        if problem == .reading { store.readKeychain() } else { store.rewriteKeychain() }
                    }
                }
            }
        }
    }
}

private struct PathField: View {
    let title: String
    @Binding var path: String
    var directory = true

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField("", text: $path).labelsHidden()
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = directory
                    panel.canChooseFiles = !directory
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        path = url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                    }
                }
            }
        }
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject var store: ConfigStore
    var body: some View {
        Form {
            Section {
                Picker("Look", selection: $store.config.appearance) {
                    ForEach(AppAppearance.allCases) { Text($0.label).tag($0) }
                }
                Picker("Show macRipper in", selection: $store.config.iconPlacement) {
                    ForEach(IconPlacement.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("Without the Dock icon, open macRipper’s window and settings from the menu bar.")
                    .foregroundStyle(.secondary)
            }
            Section("Workflow") {
                Toggle("Rip automatically when a disc is inserted", isOn: $store.config.autoRip)
                Toggle("Wait for corrections before ripping", isOn: $store.config.manualWaitEnabled)
                NumberStepper(title: "Wait time", value: $store.config.manualWaitSeconds, range: 5...1800, step: 5,
                              unit: "seconds")
                    .disabled(!store.config.manualWaitEnabled)
                Toggle("Eject disc after ripping", isOn: $store.config.autoEject)
                Toggle("Eject disc on failure", isOn: $store.config.ejectOnFailure)
            }
            Section {
                Picker("Check for new versions", selection: $store.config.updateInterval) {
                    ForEach(UpdateInterval.allCases) { Text($0.label).tag($0) }
                }
                Picker("Versions", selection: $store.config.updateChannel) {
                    ForEach(UpdateChannel.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Updates")
            } footer: {
                Text("macRipper asks GitHub and tells you when there is a new version; nothing is downloaded or installed. Beta also announces pre-releases, which may still have problems.")
                    .foregroundStyle(.secondary)
            }
            Section("Folders") {
                PathField(title: "Raw files", path: $store.config.rawPath)
                PathField(title: "Transcode", path: $store.config.transcodePath)
                PathField(title: "Finished videos", path: $store.config.completedPath)
                PathField(title: "Music", path: $store.config.musicPath)
                PathField(title: "ISO images", path: $store.config.dataPath)
                PathField(title: "Vinyl & tape recordings", path: $store.config.analogRecordingsPath)
            }
        }
        .formStyle(.grouped)
    }
}

/// A number with its value right next to the stepper arrows, as in Apple's own settings.
private struct NumberStepper: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var unit: String?

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: clamped, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 56)
                Stepper(title, value: $value, in: range, step: step)
                    .labelsHidden()
                if let unit {
                    Text(unit).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Typed values outside the range snap to its ends.
    private var clamped: Binding<Int> {
        Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) })
    }
}

private extension Binding where Value == Int {
    /// Shows a number of seconds as whole minutes.
    var minutes: Binding<Int> {
        Binding(get: { wrappedValue / 60 }, set: { wrappedValue = $0 * 60 })
    }
}

private struct VideoSettings: View {
    @EnvironmentObject var store: ConfigStore
    @ViewState private var editing: CustomPreset?
    @ViewState private var importError: String?

    var body: some View {
        Form {
            Section("Ripping (MakeMKV)") {
                Picker("Method", selection: $store.config.ripMethod) {
                    ForEach(VideoRipMethod.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Rip main feature only", isOn: $store.config.mainFeatureOnly)
                NumberStepper(title: "Minimum length", value: $store.config.minLengthSeconds.minutes,
                              range: 0...240, unit: "minutes")
                NumberStepper(title: "Maximum length", value: $store.config.maxLengthSeconds.minutes,
                              range: 1...1667, step: 10, unit: "minutes")
                Toggle(isOn: $store.config.preventFakeTitles) {
                    Text("Fake title protection")
                    Text("Discs with 99 or more titles rip only the main feature.")
                }
                TextField("Additional makemkvcon arguments", text: $store.config.makemkvArgs)
            }
            Section {
                Toggle("Skip transcoding (keep MKV as is)", isOn: $store.config.skipTranscode)
                Group {
                    Picker("Transcoder", selection: $store.config.transcoder) {
                        ForEach(Transcoder.allCases) { Text($0.label).tag($0) }
                    }
                    PresetPicker(title: "DVD preset", selection: presetBinding(bluray: false),
                                 transcoder: store.config.transcoder)
                    PresetPicker(title: "Blu-ray preset", selection: presetBinding(bluray: true),
                                 transcoder: store.config.transcoder)
                    if store.config.transcoder == .handbrake {
                        TextField("Additional HandBrake arguments", text: $store.config.handbrakeExtraArgs)
                    }
                    TextField("File extension", text: $store.config.destinationExtension)
                    NumberStepper(title: "Concurrent transcodes", value: $store.config.maxConcurrentTranscodes,
                                  range: 1...8)
                }
                .disabled(store.config.skipTranscode)
            } header: {
                Text("Transcoding")
            } footer: {
                Text(store.config.transcoder == .handbrake
                     ? "These are HandBrake’s built-in presets with the same names as in HandBrake."
                     : "Presets are named after the FFmpeg encoder and its -preset: slower presets make smaller files. Audio and subtitles are copied unchanged.")
                    .foregroundStyle(.secondary)
            }
            customPresetSection
            Section("Output") {
                Toggle("Delete raw files when done", isOn: $store.config.deleteRawFiles)
                TextField("Extras subfolder", text: $store.config.extrasSubfolder)
                Toggle("Download posters", isOn: $store.config.ripPosters)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { preset in
            CustomPresetEditor(preset: preset, isNew: !store.config.customPresets.contains { $0.id == preset.id })
        }
        .alert("The preset could not be imported", isPresented: Binding(get: { importError != nil },
                                                                         set: { if !$0 { importError = nil } })) {
            Button("OK") {}
        } message: {
            Text(importError ?? "")
        }
    }

    private var transcoder: Transcoder { store.config.transcoder }

    private func presetBinding(bluray: Bool) -> Binding<String> {
        switch (transcoder, bluray) {
        case (.handbrake, false): $store.config.handbrakePresetDVD
        case (.handbrake, true): $store.config.handbrakePresetBD
        case (.ffmpeg, false): $store.config.ffmpegPresetDVD
        case (.ffmpeg, true): $store.config.ffmpegPresetBD
        }
    }

    private var customPresetSection: some View {
        let presets = store.config.customPresets.filter { $0.transcoder == transcoder }
        return Section {
            ForEach(presets) { preset in
                LabeledContent {
                    Button("Edit…") { editing = preset }
                } label: {
                    Text(preset.name)
                    Text(preset.summary)
                }
                .contextMenu {
                    Button("Edit…") { editing = preset }
                    Button("Duplicate") {
                        var copy = preset
                        copy.id = UUID()
                        copy.name += " Copy"
                        store.config.customPresets.append(copy)
                    }
                    Divider()
                    Button("Delete", role: .destructive) { store.deletePreset(preset) }
                }
            }
            HStack {
                Spacer()
                if transcoder == .handbrake {
                    Button("Import from HandBrake…") { importHandBrakePresets() }
                }
                Button("New Preset…") {
                    editing = CustomPreset(name: "", transcoder: transcoder,
                                           basePreset: store.config.handbrakePresetDVD.hasPrefix(CustomPreset.prefix)
                                               ? HandBrakePresets.defaultDVD : store.config.handbrakePresetDVD,
                                           arguments: transcoder == .ffmpeg
                                               ? store.config.ffmpegArguments(bluray: false).joined(separator: " ") : "")
                }
            }
            .disabled(store.config.skipTranscode)
        } header: {
            Text("Custom \(transcoder == .handbrake ? "HandBrake" : "FFmpeg") Presets")
        } footer: {
            Text(transcoder == .handbrake
                 ? "A custom preset changes a built-in preset with additional HandBrakeCLI arguments, or uses presets you exported in HandBrake with Presets › Export."
                 : "A custom preset holds the FFmpeg arguments between the input and the output file.")
                .foregroundStyle(.secondary)
        }
    }

    private func importHandBrakePresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a preset file exported from HandBrake."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            store.config.customPresets += try HandBrakePresets.importPresets(from: url)
        } catch {
            importError = error.localizedDescription
        }
    }
}

/// Menu of the built-in and custom presets of a transcoder.
private struct PresetPicker: View {
    let title: String
    @Binding var selection: String
    let transcoder: Transcoder
    @EnvironmentObject var store: ConfigStore

    var body: some View {
        Picker(title, selection: $selection) {
            switch transcoder {
            case .handbrake:
                ForEach(HandBrakePresets.categories) { category in
                    Section(category.name) {
                        ForEach(category.presets, id: \.self) { Text($0).tag($0) }
                    }
                }
            case .ffmpeg:
                ForEach(FFmpegPresets.encoders) { encoder in
                    Section(encoder.title) {
                        ForEach(encoder.presets) { Text($0.name).tag($0.name) }
                    }
                }
            }
            let custom = store.config.customPresets.filter { $0.transcoder == transcoder }
            if !custom.isEmpty {
                Section("Custom") {
                    ForEach(custom) { Text($0.name).tag($0.reference) }
                }
            }
            if !isKnown {
                // A preset name typed in an older version, or a custom preset that no longer exists.
                Section {
                    Text(store.config.presetName(selection)).tag(selection)
                }
            }
        }
    }

    private var isKnown: Bool {
        if store.config.customPreset(selection)?.transcoder == transcoder { return true }
        return transcoder == .handbrake ? HandBrakePresets.all.contains(selection) : FFmpegPresets.all.contains(selection)
    }
}

/// Creates or changes a custom preset.
private struct CustomPresetEditor: View {
    @ViewState var preset: CustomPreset
    let isNew: Bool
    @EnvironmentObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var confirmDelete = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $preset.name, prompt: Text("My Preset"))
                    if preset.transcoder == .handbrake {
                        if let file = preset.importedFile {
                            LabeledContent("Source", value: "Imported from HandBrake")
                                .help(file)
                        } else {
                            Picker("Based on", selection: $preset.basePreset) {
                                ForEach(HandBrakePresets.categories) { category in
                                    Section(category.name) {
                                        ForEach(category.presets, id: \.self) { Text($0).tag($0) }
                                    }
                                }
                            }
                        }
                        TextField("Additional arguments", text: $preset.arguments, prompt: Text("e.g. --quality 20"))
                            .font(.body.monospaced())
                    } else {
                        Picker("Start from", selection: startFrom) {
                            Text("Choose…").tag("")
                            ForEach(FFmpegPresets.encoders) { encoder in
                                Section(encoder.title) {
                                    ForEach(encoder.presets) { Text($0.name).tag($0.name) }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Arguments")
                            TextEditor(text: $preset.arguments)
                                .font(.body.monospaced())
                                .frame(height: 70)
                                .scrollContentBackground(.hidden)
                        }
                    }
                } header: {
                    Text(isNew ? "New \(preset.transcoder.label) Preset" : "Edit \(preset.transcoder.label) Preset")
                } footer: {
                    Text(preset.transcoder == .handbrake
                         ? "Arguments are added after the preset, so they change its settings, e.g. --encoder x265 --quality 20."
                         : "Arguments between the input and the output file, e.g. -map 0 -c:v libx265 -crf 22 -c:a copy.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                if !isNew {
                    Button("Delete Preset…", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(preset.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .confirmationDialog("Delete “\(preset.name)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                store.deletePreset(preset)
                dismiss()
            }
        } message: {
            Text("Discs that use this preset are transcoded with the default preset instead.")
        }
    }

    /// Fills the arguments from a built-in FFmpeg preset.
    private var startFrom: Binding<String> {
        Binding(get: { FFmpegPresets.builtIn.first { $0.arguments == preset.arguments }?.name ?? "" },
                set: { name in
                    if let builtIn = FFmpegPresets.builtIn.first(where: { $0.name == name }) {
                        preset.arguments = builtIn.arguments
                    }
                })
    }

    private func save() {
        preset.name = preset.name.trimmingCharacters(in: .whitespaces)
        if let index = store.config.customPresets.firstIndex(where: { $0.id == preset.id }) {
            store.config.customPresets[index] = preset
        } else {
            store.config.customPresets.append(preset)
        }
        dismiss()
    }
}

private extension CustomPreset {
    var summary: String {
        switch transcoder {
        case .handbrake:
            let base = importedFile == nil ? "Based on \(basePreset)" : "Imported from HandBrake"
            return arguments.isEmpty ? base : "\(base) · \(arguments)"
        case .ffmpeg:
            return arguments.isEmpty ? "No arguments" : arguments
        }
    }
}

private extension ConfigStore {
    /// Removes a custom preset; disc types that used it go back to the default preset.
    func deletePreset(_ preset: CustomPreset) {
        config.customPresets.removeAll { $0.id == preset.id }
        let ref = preset.reference
        if config.handbrakePresetDVD == ref { config.handbrakePresetDVD = HandBrakePresets.defaultDVD }
        if config.handbrakePresetBD == ref { config.handbrakePresetBD = HandBrakePresets.defaultBD }
        if config.ffmpegPresetDVD == ref { config.ffmpegPresetDVD = FFmpegPresets.defaultDVD }
        if config.ffmpegPresetBD == ref { config.ffmpegPresetBD = FFmpegPresets.defaultBD }
        if let file = preset.importedFile, !config.customPresets.contains(where: { $0.importedFile == file }) {
            try? FileManager.default.removeItem(at: HandBrakePresets.importFolder.appendingPathComponent(file))
        }
    }
}

private struct AudioSettings: View {
    @EnvironmentObject var store: ConfigStore
    var body: some View {
        Form {
            Section("Audio CD") {
                Picker("Format", selection: $store.config.audioFormat) {
                    ForEach(AudioFormat.allCases) { Text($0.label).tag($0) }
                }
                if store.config.audioFormat == .aac {
                    Picker("Bitrate", selection: $store.config.aacBitrate) {
                        ForEach([128_000, 192_000, 256_000, 320_000], id: \.self) { Text("\($0 / 1000) kbit/s").tag($0) }
                    }
                }
            }
            Section {
                Toggle("Look up metadata on MusicBrainz", isOn: $store.config.musicBrainzLookup)
                Toggle("Wait for me when a CD is not found", isOn: $store.config.audioWaitWhenUnknown)
            } header: {
                Text("Metadata")
            } footer: {
                Text("Unknown CDs are not ripped until you entered or searched the album and clicked Start Now.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Also search Apple Music (up to 3000 × 3000 px)", isOn: $store.config.audioCoverFromAppleMusic)
                Picker("Embed in files", selection: $store.config.audioEmbedCoverMaxPixels) {
                    Text("Original (max. 3000 px)").tag(3000)
                    Text("Up to 1600 px").tag(1600)
                    Text("Up to 1000 px").tag(1000)
                    Text("Up to 600 px").tag(600)
                    Text("Don’t embed").tag(0)
                }
                Picker("Save next to the music as", selection: $store.config.audioCoverFileName) {
                    Text("cover.jpg / .png").tag("cover")
                    Text("folder.jpg / .png").tag("folder")
                    Text("front.jpg / .png").tag("front")
                }
            } header: {
                Text("Cover Art")
            } footer: {
                Text("The cover file next to the music is always the original in full resolution. Larger covers are scaled down only for embedding, which keeps every track small and compatible with car stereos and older players.")
                    .foregroundStyle(.secondary)
            }
            Section {
                TextField("Folder pattern", text: $store.config.audioFolderPattern)
                TextField("File pattern", text: $store.config.audioFilePattern)
            } header: {
                Text("File Names")
            } footer: {
                Text("Placeholders: {artist} (album artist) {trackartist} {album} {year} {genre} {disc} {track} {title}. Albums with several discs get a “{disc}-” prefix automatically unless the pattern uses {disc}.")
                    .foregroundStyle(.secondary)
            }
            Section("Data Disc") {
                Picker("Image", selection: $store.config.dataImageFormat) {
                    ForEach(DataImageFormat.allCases) { Text($0.label).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct MetadataSettings: View {
    @EnvironmentObject var store: ConfigStore
    var body: some View {
        Form {
            KeychainNotice()
            Section("Video") {
                Toggle("Identify titles automatically", isOn: $store.config.getVideoTitle)
                Picker("Provider", selection: $store.config.metadataProvider) {
                    ForEach(MetadataProvider.allCases) { Text($0.label).tag($0) }
                }
                SecureField("OMDb API key", text: $store.config.omdbAPIKey)
                SecureField("TMDb API key / token", text: $store.config.tmdbAPIKey)
                Link("Get an OMDb key", destination: URL(string: "https://www.omdbapi.com/apikey.aspx")!)
                Link("Get a TMDb key", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
            }
        }
        .formStyle(.grouped)
    }
}

private struct NotificationSettings: View {
    @EnvironmentObject var store: ConfigStore
    @ViewState private var testing = false
    @ViewState private var showVariables = false

    var body: some View {
        Form {
            KeychainNotice()
            Section("Notify Me When") {
                ForEach(NotificationEvent.allCases) { event in
                    Toggle(event.label, isOn: $store.config[dynamicMember: event.isEnabledKeyPath])
                }
            }

            Section {
                ForEach(NotificationEvent.allCases) { event in
                    TemplateEditor(event: event)
                }
                Button("Restore Default Messages") {
                    let defaults = AppConfig()
                    for event in NotificationEvent.allCases {
                        store.config[keyPath: event.titleKeyPath] = defaults[keyPath: event.titleKeyPath]
                        store.config[keyPath: event.bodyKeyPath] = defaults[keyPath: event.bodyKeyPath]
                    }
                }
            } header: {
                HStack {
                    Text("Messages")
                    Button { showVariables = true } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help("Show the variables you can use in messages")
                        .accessibilityLabel("Available variables")
                        .popover(isPresented: $showVariables, arrowEdge: .bottom) { VariableHelp() }
                }
            } footer: {
                Text("Write {variable} to insert job details, e.g. {title} or {duration}. The messages are used by every service below.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("macOS notifications", isOn: $store.config.notifyLocal)
            }

            ServiceSection(title: "Pushover", isOn: $store.config.pushoverEnabled) {
                SecureField("User key", text: $store.config.pushoverUserKey)
                SecureField("App token", text: $store.config.pushoverAppToken)
                Picker("Priority", selection: $store.config.pushoverPriority) {
                    Text("Lowest").tag(-2)
                    Text("Low").tag(-1)
                    Text("Normal").tag(0)
                    Text("High").tag(1)
                }
                TextField("Sound", text: $store.config.pushoverSound, prompt: Text("Default"))
                TextField("Device", text: $store.config.pushoverDevice, prompt: Text("All devices"))
            }
            ServiceSection(title: "Pushbullet", isOn: $store.config.pushbulletEnabled) {
                SecureField("Access token", text: $store.config.pushbulletKey)
            }
            ServiceSection(title: "IFTTT", isOn: $store.config.iftttEnabled) {
                SecureField("Webhook key", text: $store.config.iftttKey)
                TextField("Event name", text: $store.config.iftttEvent)
            }
            ServiceSection(title: "ntfy", isOn: $store.config.ntfyEnabled) {
                TextField("Topic URL", text: $store.config.ntfyURL, prompt: Text("https://ntfy.sh/my-topic"))
            }
            ServiceSection(title: "JSON Webhook", isOn: $store.config.webhookEnabled) {
                TextField("URL", text: $store.config.webhookURL)
            }
            ServiceSection(title: "Apprise", isOn: $store.config.appriseEnabled) {
                VStack(alignment: .leading) {
                    Text("Apprise URLs (one per line, requires `apprise`)")
                    TextEditor(text: $store.config.appriseURLs).font(.body.monospaced()).frame(height: 60)
                }
            }

            Section {
                Button(testing ? "Sending…" : "Send Test Notification") {
                    testing = true
                    Task {
                        await Notifier.send(.finished, job: NotificationTemplate.sampleJob, config: store.config, force: true)
                        testing = false
                    }
                }
                .disabled(testing)
            } footer: {
                Text("Sends the “Job finished” message with an example movie to every enabled service.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Section whose header switch turns a notification service on or off.
private struct ServiceSection<Content: View>: View {
    let title: String
    @Binding var isOn: Bool
    @ViewBuilder var content: Content

    var body: some View {
        Section {
            content.disabled(!isOn)
        } header: {
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

private struct TemplateEditor: View {
    let event: NotificationEvent
    @EnvironmentObject var store: ConfigStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(event.label).font(.headline)
            TextField("Title", text: $store.config[dynamicMember: event.titleKeyPath])
            TextField("Message", text: $store.config[dynamicMember: event.bodyKeyPath], axis: .vertical)
                .lineLimit(1...4)
            let preview = NotificationTemplate.render(event, job: previewJob, config: store.config)
            Text("Preview: \(preview.title) — \(preview.body)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }

    private var previewJob: Job {
        var job = NotificationTemplate.sampleJob
        switch event {
        case .ripStarted:
            job.status = .ripping
            job.finished = nil
            job.created = Date().addingTimeInterval(-75)
        case .finished: break
        case .failed:
            job.status = .failed
            job.errorMessage = "makemkvcon exited with code 1"
        }
        return job
    }
}

/// Reference of all template variables, shown from the info button.
private struct VariableHelp: View {
    var body: some View {
        let example = NotificationTemplate.values(for: NotificationTemplate.sampleJob)
        VStack(alignment: .leading, spacing: 10) {
            Text("Message Variables").font(.headline)
            Text("Put a variable in braces, e.g. {title} finished in {duration}. Unknown variables are left as typed.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text("Variable").bold()
                        Text("Meaning").bold()
                        Text("Example").bold()
                    }
                    Divider()
                    ForEach(NotificationTemplate.variables) { variable in
                        GridRow {
                            Text("{\(variable.name)}").font(.body.monospaced()).textSelection(.enabled)
                            Text(variable.description).fixedSize(horizontal: false, vertical: true)
                            Text(example[variable.name].flatMap { $0.isEmpty ? nil : $0 } ?? "–")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 180, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding()
        .frame(width: 620, height: 460)
    }
}

private struct AdvancedSettings: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var webServer: WebServer
    @ViewState private var confirmReset = false
    var body: some View {
        Form {
            KeychainNotice()
            Section {
                PathField(title: "makemkvcon", path: $store.config.makemkvconPath, directory: false)
                PathField(title: "HandBrakeCLI", path: $store.config.handbrakeCLIPath, directory: false)
                PathField(title: "ffmpeg", path: $store.config.ffmpegPath, directory: false)
            } header: {
                Text("Tool Paths")
            } footer: {
                Text("Leave a path empty to find the tool automatically.")
                    .foregroundStyle(.secondary)
            }
            Section {
                PathField(title: "Script", path: $store.config.postJobScript, directory: false)
            } header: {
                Text("After the Job")
            } footer: {
                Text("Called with the arguments title, output path, disc type and status.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Enable web interface", isOn: $store.config.webServerEnabled)
                Toggle("Allow access from other devices", isOn: $store.config.webServerAllowRemote)
                    .disabled(!store.config.webServerEnabled)
                // Ports below 1024 are reserved for the system.
                TextField("Port", value: $store.config.webServerPort.clamped(to: 1024...65535),
                          format: .number.grouping(.never))
                if store.config.webServerEnabled, let problem = webServer.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.red.asText)
                }
                if store.config.webServerEnabled, let url = store.config.webInterfaceURL {
                    LabeledContent("Address") {
                        HStack {
                            Button("Copy Link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            }
                            Button("Open") { NSWorkspace.shared.open(url) }
                        }
                    }
                    LabeledContent("Access token") {
                        Button("Generate New Token") { store.config.webServerToken = WebServer.generateToken() }
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Web Interface")
                    ExperimentalBadge()
                }
            } footer: {
                Text("The web interface is experimental and may not work as expected. Every request needs the access token, which is part of the link. Without “Allow access from other devices” the interface is only reachable on this Mac. The connection is not encrypted (plain HTTP), so allow other devices only in a network you trust.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Reset All Settings…", role: .destructive) { confirmReset = true }
                    .confirmationDialog("Reset all settings?", isPresented: $confirmReset) {
                        Button("Reset", role: .destructive) { store.config = AppConfig() }
                    } message: {
                        Text("All options, API keys, custom presets and notification settings are set back to their defaults.")
                    }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExperimentalBadge: View {
    var body: some View {
        Text("Experimental")
            .font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(Color.orange.asText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.orange.opacity(0.15), in: Capsule())
            .accessibilityLabel("Experimental feature")
    }
}
