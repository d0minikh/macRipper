import Foundation

/// Where macRipper shows its icon. At least one of the two stays visible so the app remains reachable.
enum IconPlacement: String, CaseIterable, Identifiable {
    case dock, menuBar, both
    var id: String { rawValue }
    var label: String {
        switch self {
        case .dock: "Dock"
        case .menuBar: "Menu Bar"
        case .both: "Dock and Menu Bar"
        }
    }
}

/// A transcoding preset the user made. HandBrake presets start from a built-in preset or from a preset file
/// exported in HandBrake; FFmpeg presets are complete encoder arguments.
struct CustomPreset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var transcoder: Transcoder
    /// HandBrake: the built-in preset this one changes. Unused for imported presets and for FFmpeg.
    var basePreset = HandBrakePresets.defaultDVD
    /// HandBrake: arguments added after the preset. FFmpeg: the encoder arguments between input and output.
    var arguments = ""
    /// HandBrake: file name of an imported preset file in `HandBrakePresets.importFolder`.
    var importedFile: String?

    /// Value stored in the preset settings to select this preset.
    var reference: String { CustomPreset.prefix + id.uuidString }
    static let prefix = "custom:"
}

extension AppConfig {
    var iconPlacement: IconPlacement {
        get {
            switch (showDockIcon, showMenuBarIcon) {
            case (true, true): .both
            case (false, true): .menuBar
            default: .dock
            }
        }
        set {
            showDockIcon = newValue != .menuBar
            showMenuBarIcon = newValue != .dock
        }
    }

    /// The custom preset a preset setting points to, if it points to one.
    func customPreset(_ reference: String) -> CustomPreset? {
        guard reference.hasPrefix(CustomPreset.prefix) else { return nil }
        let id = UUID(uuidString: String(reference.dropFirst(CustomPreset.prefix.count)))
        return customPresets.first { $0.id == id }
    }

    /// Name shown for a preset setting: the HandBrake preset name or the custom preset's name.
    func presetName(_ reference: String) -> String {
        if reference.hasPrefix(CustomPreset.prefix) { return customPreset(reference)?.name ?? "Missing Custom Preset" }
        return reference
    }

    /// HandBrakeCLI arguments that select the preset for a disc type, including the additional arguments.
    func handbrakePresetArguments(bluray: Bool) -> [String] {
        let reference = bluray ? handbrakePresetBD : handbrakePresetDVD
        var args: [String]
        if let custom = customPreset(reference) {
            if let file = custom.importedFile {
                // Only a file name inside the import folder; the stored value comes from config.json.
                let name = (file as NSString).lastPathComponent
                args = ["--preset-import-file", HandBrakePresets.importFolder.appendingPathComponent(name).path,
                        "--preset", custom.name]
            } else {
                args = ["--preset", custom.basePreset]
            }
            args += VideoTranscoder.splitArgs(custom.arguments)
        } else if reference.hasPrefix(CustomPreset.prefix) {
            // The custom preset was deleted; fall back to the default instead of failing the job.
            args = ["--preset", bluray ? HandBrakePresets.defaultBD : HandBrakePresets.defaultDVD]
        } else {
            args = ["--preset", reference]
        }
        return args + VideoTranscoder.splitArgs(handbrakeExtraArgs)
    }

    /// FFmpeg arguments between input and output for a disc type.
    func ffmpegArguments(bluray: Bool) -> [String] {
        let reference = bluray ? ffmpegPresetBD : ffmpegPresetDVD
        if let custom = customPreset(reference) { return VideoTranscoder.splitArgs(custom.arguments) }
        let preset = FFmpegPresets.builtIn.first { $0.name == reference }
            ?? FFmpegPresets.builtIn.first { $0.name == (bluray ? FFmpegPresets.defaultBD : FFmpegPresets.defaultDVD) }!
        return VideoTranscoder.splitArgs(preset.arguments)
    }
}

/// HandBrake's built-in presets, named and grouped exactly as in HandBrake 1.11 for Mac.
enum HandBrakePresets {
    static let defaultDVD = "HQ 720p30 Surround"
    static let defaultBD = "HQ 1080p30 Surround"

    struct Category: Identifiable {
        let name: String
        let presets: [String]
        var id: String { name }
    }

    static let categories: [Category] = [
        Category(name: "General", presets: [
            "Very Fast 2160p60 4K AV1", "Very Fast 2160p60 4K HEVC", "Very Fast 1080p30", "Very Fast 720p30",
            "Very Fast 576p25", "Very Fast 480p30",
            "Fast 2160p60 4K AV1", "Fast 2160p60 4K HEVC", "Fast 1080p30", "Fast 720p30", "Fast 576p25", "Fast 480p30",
            "HQ 2160p60 4K AV1 Surround", "HQ 2160p60 4K HEVC Surround", "HQ 1080p30 Surround", "HQ 720p30 Surround",
            "HQ 576p25 Surround", "HQ 480p30 Surround",
            "Super HQ 2160p60 4K AV1 Surround", "Super HQ 2160p60 4K HEVC Surround", "Super HQ 1080p30 Surround",
            "Super HQ 720p30 Surround", "Super HQ 576p25 Surround", "Super HQ 480p30 Surround",
        ]),
        Category(name: "Web", presets: [
            "Creator 2160p60 4K", "Creator 1440p60 2.5K", "Creator 1080p60", "Creator 720p60",
            "Social 25 MB 30 Seconds 1080p60", "Social 25 MB 1 Minute 720p60", "Social 25 MB 2 Minutes 540p60",
            "Social 25 MB 5 Minutes 360p60", "Social 10 MB 30 Seconds 720p60", "Social 10 MB 1 Minute 540p60",
            "Social 10 MB 2 Minutes 360p60",
        ]),
        Category(name: "Devices", presets: [
            "Amazon Fire 2160p60 4K HEVC Surround", "Amazon Fire 1080p30 Surround", "Amazon Fire 720p30",
            "Android 1080p30", "Android 720p30", "Android 576p25", "Android 480p30",
            "Apple 2160p60 4K HEVC Surround", "Apple 1080p60 Surround", "Apple 1080p30 Surround",
            "Apple 720p30 Surround", "Apple 540p30 Surround",
            "Chromecast 2160p60 4K HEVC Surround", "Chromecast 1080p60 Surround", "Chromecast 1080p30 Surround",
            "Playstation 2160p60 4K Surround", "Playstation 1080p30 Surround", "Playstation 720p30", "Playstation 540p30",
            "Roku 2160p60 4K HEVC Surround", "Roku 1080p30 Surround", "Roku 720p30 Surround", "Roku 576p25",
            "Roku 480p30", "Xbox 1080p30 Surround",
        ]),
        Category(name: "Matroska", presets: [
            "AV1 MKV 2160p60 4K",
            "H.265 MKV 2160p60 4K", "H.265 MKV 1080p30", "H.265 MKV 720p30", "H.265 MKV 576p25", "H.265 MKV 480p30",
            "H.264 MKV 2160p60 4K", "H.264 MKV 1080p30", "H.264 MKV 720p30", "H.264 MKV 576p25", "H.264 MKV 480p30",
            "VP9 MKV 2160p60 4K", "VP9 MKV 1080p30", "VP9 MKV 720p30", "VP9 MKV 576p25", "VP9 MKV 480p30",
        ]),
        Category(name: "Hardware", presets: [
            "H.265 Apple VideoToolbox 2160p 4K", "H.265 Apple VideoToolbox 1080p",
        ]),
        Category(name: "Professional", presets: [
            "Production Max", "Production Standard", "Production Proxy 1080p", "Production Proxy 540p",
            "Production ProRes 422 HQ", "Production ProRes 422", "Production ProRes 422 LT",
            "Production ProRes Proxy 2160p", "Production ProRes Proxy 1080p", "Production ProRes Proxy 540p",
            "Preservation FFV1", "Preservation FFV1 FLAC", "Preservation FFV1 PCM",
        ]),
    ]

    static let all: Set<String> = Set(categories.flatMap(\.presets))

    /// Preset files imported from HandBrake are copied here, so moving the original does not break a preset.
    static var importFolder: URL {
        let url = AppPaths.support.appendingPathComponent("HandBrake Presets", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    enum ImportError: LocalizedError {
        case noPresets
        var errorDescription: String? { "The file contains no HandBrake presets." }
    }

    /// Names of the presets in a file exported with File › Export in HandBrake, folders included.
    static func presetNames(in data: Data) throws -> [String] {
        let root = try JSONSerialization.jsonObject(with: data)
        var names: [String] = []
        func collect(_ object: Any) {
            if let list = object as? [Any] { list.forEach(collect); return }
            guard let dict = object as? [String: Any] else { return }
            if dict["Folder"] as? Bool == true {
                collect(dict["ChildrenArray"] ?? [])
            } else if let name = dict["PresetName"] as? String {
                names.append(name)
            }
            if let list = dict["PresetList"] { collect(list) }
        }
        collect(root)
        guard !names.isEmpty else { throw ImportError.noPresets }
        return names
    }

    /// Copies an exported HandBrake preset file and makes a custom preset for every preset in it.
    static func importPresets(from url: URL) throws -> [CustomPreset] {
        let data = try Data(contentsOf: url)
        let names = try presetNames(in: data)
        let file = UUID().uuidString + ".json"
        try data.write(to: importFolder.appendingPathComponent(file), options: .atomic)
        return names.map { CustomPreset(name: $0, transcoder: .handbrake, importedFile: file) }
    }
}

/// Built-in FFmpeg presets. Each is named after the FFmpeg encoder and its `-preset`, so the names match what
/// FFmpeg itself uses. Audio and subtitles are copied unchanged.
enum FFmpegPresets {
    struct Preset: Identifiable, Hashable {
        let name: String
        let encoder: String
        let arguments: String
        var id: String { name }
    }

    struct Encoder: Identifiable {
        let name: String
        let title: String
        let presets: [Preset]
        var id: String { name }
    }

    static let defaultDVD = "libx265 medium"
    static let defaultBD = "libx265 medium"

    private static let x26xPresets = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow",
                                      "slower", "veryslow"]

    static let encoders: [Encoder] = [
        Encoder(name: "libx265", title: "H.265 / HEVC (libx265)", presets: x26xPresets.map {
            Preset(name: "libx265 \($0)", encoder: "libx265",
                   arguments: "-map 0 -c:v libx265 -preset \($0) -crf 22 -c:a copy -c:s copy")
        }),
        Encoder(name: "libx264", title: "H.264 / AVC (libx264)", presets: x26xPresets.map {
            Preset(name: "libx264 \($0)", encoder: "libx264",
                   arguments: "-map 0 -c:v libx264 -preset \($0) -crf 20 -c:a copy -c:s copy")
        }),
        Encoder(name: "libsvtav1", title: "AV1 (libsvtav1)", presets: [2, 4, 6, 8, 10].map {
            Preset(name: "libsvtav1 \($0)", encoder: "libsvtav1",
                   arguments: "-map 0 -c:v libsvtav1 -preset \($0) -crf 30 -c:a copy -c:s copy")
        }),
        Encoder(name: "videotoolbox", title: "Apple VideoToolbox (hardware)", presets: [
            Preset(name: "hevc_videotoolbox", encoder: "hevc_videotoolbox",
                   arguments: "-map 0 -c:v hevc_videotoolbox -q:v 65 -tag:v hvc1 -c:a copy -c:s copy"),
            Preset(name: "h264_videotoolbox", encoder: "h264_videotoolbox",
                   arguments: "-map 0 -c:v h264_videotoolbox -q:v 65 -c:a copy -c:s copy"),
        ]),
    ]

    static let builtIn: [Preset] = encoders.flatMap(\.presets)
    static let all: Set<String> = Set(builtIn.map(\.name))
}
