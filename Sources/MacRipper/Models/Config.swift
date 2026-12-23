import Foundation

enum AppPaths {
    /// Test runs and launches with the MACRIPPER_* debug hooks (sample jobs, clearing the history …) keep their own
    /// data, so they never touch the real job history or settings. Normal launches, Xcode's Debug runs included,
    /// share the real data.
    static let isolated = isIsolated(processName: ProcessInfo.processInfo.processName,
                                     environment: ProcessInfo.processInfo.environment)

    static func isIsolated(processName: String, environment: [String: String]) -> Bool {
        // Anything else is a test runner: xctest, swiftpm-testing-helper.
        if processName.caseInsensitiveCompare("macRipper") != .orderedSame { return true }
        return environment.keys.contains { $0.hasPrefix("XCTest") || $0.hasPrefix("MACRIPPER_") }
    }

    static let folderName = isolated ? "macRipper-Debug" : "macRipper"

    static let support: URL = privateFolder(
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folderName, isDirectory: true))

    static let logs: URL = privateFolder(
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(folderName)", isDirectory: true))

    /// Creates a folder only the current user can open. Folders made by older versions with the default permissions
    /// are tightened as well; `createDirectory` leaves an existing folder as it is.
    private static func privateFolder(_ url: URL) -> URL {
        let fm = FileManager.default
        adoptSpelling(url)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Up to 1.0.0 Beta 5 the app and its folders were spelled "MacRipper". Renames such a folder to today's `url`; on a
    /// case-sensitive volume the app would start without its settings and history otherwise.
    static func adoptSpelling(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let old = name.replacingOccurrences(of: "macRipper", with: "MacRipper")
        let present = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        guard old != name, present.contains(old), !present.contains(name) else { return }
        rename(parent.appendingPathComponent(old).path, url.path)
    }

    static var configFile: URL { support.appendingPathComponent("config.json") }

    /// Writes app data readable by the current user only. The file never exists with wider permissions: it is written
    /// to a private temporary file first, which then replaces the old one.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        // rename(2) replaces atomically and keeps the new file's permissions (replaceItemAt would keep the old ones).
        guard rename(temp.path, url.path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(code)
        }
    }
    static var jobsFile: URL { support.appendingPathComponent("jobs.json") }
}

enum AppAppearance: String, Codable, CaseIterable, Identifiable {
    case dark, system, light
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum UpdateInterval: String, Codable, CaseIterable, Identifiable {
    case daily, weekly, monthly, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .daily: "Daily"
        case .weekly: "Weekly"
        case .monthly: "Monthly"
        case .off: "Off"
        }
    }

    /// Time between two checks. A little short of the full period, so a check does not slip to the next day.
    var seconds: TimeInterval? {
        switch self {
        case .daily: 20 * 3600
        case .weekly: 7 * 86_400 - 4 * 3600
        case .monthly: 30 * 86_400 - 4 * 3600
        case .off: nil
        }
    }
}

enum UpdateChannel: String, Codable, CaseIterable, Identifiable {
    case stable, beta
    var id: String { rawValue }
    var label: String { self == .stable ? "Stable" : "Beta" }
}

enum VideoRipMethod: String, Codable, CaseIterable, Identifiable {
    case mkv, backup
    var id: String { rawValue }
    var label: String { self == .mkv ? "MKV (individual titles)" : "Backup (decrypted folder)" }
}

enum Transcoder: String, Codable, CaseIterable, Identifiable {
    case handbrake, ffmpeg
    var id: String { rawValue }
    var label: String { self == .handbrake ? "HandBrakeCLI" : "FFmpeg" }
}

enum MetadataProvider: String, Codable, CaseIterable, Identifiable {
    case omdb, tmdb, none
    var id: String { rawValue }
    var label: String {
        switch self {
        case .omdb: "OMDb"
        case .tmdb: "TMDb"
        case .none: "None"
        }
    }
}

enum AudioFormat: String, Codable, CaseIterable, Identifiable {
    case flac, alac, aac, mp3, wav
    var id: String { rawValue }
    var label: String {
        switch self {
        case .flac: "FLAC"
        case .alac: "Apple Lossless (ALAC)"
        case .aac: "AAC"
        case .mp3: "MP3 (requires ffmpeg)"
        case .wav: "WAV"
        }
    }
    var fileExtension: String {
        switch self {
        case .flac: "flac"
        case .alac, .aac: "m4a"
        case .mp3: "mp3"
        case .wav: "wav"
        }
    }
}

enum DataImageFormat: String, Codable, CaseIterable, Identifiable {
    case rawISO = "raw", hybridISO = "hybrid"
    var id: String { rawValue }
    var label: String { self == .rawISO ? "1:1 image (dd)" : "Remastered ISO (hdiutil)" }
}

/// Mirrors the options of ARM's arm.yaml, adapted to macOS.
struct AppConfig: Codable, Equatable {
    // General
    var showDockIcon = true                    // at least one of Dock / menu bar icon stays visible
    var showMenuBarIcon = true
    var appearance: AppAppearance = .dark
    var autoRip = true                         // start automatically when a disc is inserted
    var manualWaitEnabled = true               // MANUAL_WAIT
    var manualWaitSeconds = 60                 // MANUAL_WAIT_TIME
    var autoEject = true                       // AUTO_EJECT
    var ejectOnFailure = true
    var maxConcurrentTranscodes = 1            // MAX_CONCURRENT_TRANSCODES
    var rawPath = "~/Movies/macRipper/raw"     // RAW_PATH
    var transcodePath = "~/Movies/macRipper/transcode" // TRANSCODE_PATH
    var completedPath = "~/Movies/macRipper/completed" // COMPLETED_PATH
    var musicPath = "~/Music/macRipper"
    var dataPath = "~/Documents/macRipper/ISO"
    var postJobScript = ""                     // BASH_SCRIPT
    var webServerEnabled = false               // ARM web UI
    var webServerPort = 8080
    var webServerToken = ""
    var webServerAllowRemote = false           // listen on all interfaces instead of localhost

    // Video
    var ripMethod: VideoRipMethod = .mkv       // RIPMETHOD
    var mainFeatureOnly = false                // MAINFEATURE
    var minLengthSeconds = 600                 // MINLENGTH
    var maxLengthSeconds = 99_999              // MAXLENGTH
    var preventFakeTitles = true               // PREVENT_99
    var skipTranscode = false                  // SKIP_TRANSCODE
    var transcoder: Transcoder = .handbrake    // USE_FFMPEG
    var handbrakePresetDVD = HandBrakePresets.defaultDVD   // HB_PRESET_DVD; a preset name or a custom preset
    var handbrakePresetBD = HandBrakePresets.defaultBD     // HB_PRESET_BD
    var handbrakeExtraArgs = ""                // HB_ARGS_DVD / HB_ARGS_BD
    var ffmpegPresetDVD = FFmpegPresets.defaultDVD         // a built-in FFmpeg preset name or a custom preset
    var ffmpegPresetBD = FFmpegPresets.defaultBD
    var customPresets: [CustomPreset] = []
    var destinationExtension = "mkv"           // DEST_EXT
    var deleteRawFiles = true                  // DELRAWFILES
    var extrasSubfolder = "Extras"             // EXTRAS_SUB
    var makemkvArgs = ""                       // MKV_ARGS
    var ripPosters = true

    // Metadata
    var metadataProvider: MetadataProvider = .omdb   // METADATA_PROVIDER
    var omdbAPIKey = ""                        // OMDB_API_KEY
    var tmdbAPIKey = ""                        // TMDB_API_KEY
    var getVideoTitle = true                   // GET_VIDEO_TITLE

    // Audio
    var audioFormat: AudioFormat = .flac
    var aacBitrate = 256_000
    var musicBrainzLookup = true
    var audioFolderPattern = "{artist}/{album} ({year})"
    var audioFilePattern = "{track} - {title}"
    var audioEmbedCoverMaxPixels = 3000       // 0 = do not embed; larger covers are downscaled for embedding
    var audioCoverFileName = "cover"          // saved as cover.jpg / cover.png next to the music
    var audioCoverFromAppleMusic = true       // also search Apple Music (up to 3000 × 3000 px)
    var audioWaitWhenUnknown = true           // do not rip unknown CDs before the user identified them

    // Analog recording
    var analogRecordingsPath = "~/Music/macRipper Recordings"
    var analogDeviceUID = ""                  // empty = the first interface
    var analogChannels = [0, 1]               // zero-based inputs of the interface
    var analogSampleRate: Double = 96_000
    var analogBitDepth = 24                   // 16, 24 or 32 (floating point)
    var analogMonitor = false                 // play the input through the Mac's output
    var analogAutoStopSeconds = 0             // stop after this much silence; 0 = never
    var analogMedium: AnalogMedium = .lp

    // Data
    var dataImageFormat: DataImageFormat = .rawISO

    // Notifications
    var notifyOnRipStart = true                // NOTIFY_RIP
    var notifyOnFinish = true                  // NOTIFY_TRANSCODE
    var notifyOnFailure = true
    var notifyLocal = true
    var updateInterval: UpdateInterval = .daily // how often to ask GitHub for a new macRipper version
    var updateChannel: UpdateChannel = .stable
    var templateRipStartedTitle = "macRipper: Rip started"
    var templateRipStartedBody = "{type}: {title}"
    var templateFinishedTitle = "macRipper: {title} is ready"
    var templateFinishedBody = "{type} finished in {duration}."
    var templateFailedTitle = "macRipper: Rip failed"
    var templateFailedBody = "{title}: {error}"
    var pushoverEnabled = true
    var pushoverPriority = 0                   // -2 (lowest) … 1 (high)
    var pushoverSound = ""                     // empty = the user's default sound
    var pushoverDevice = ""                    // empty = all devices
    var pushbulletEnabled = true
    var iftttEnabled = true
    var ntfyEnabled = true
    var webhookEnabled = true
    var appriseEnabled = true
    var pushoverUserKey = ""                   // PO_USER_KEY
    var pushoverAppToken = ""                  // PO_APP_KEY
    var pushbulletKey = ""                     // PB_KEY
    var iftttKey = ""                          // IFTTT_KEY
    var iftttEvent = "macripper_event"         // IFTTT_EVENT
    var ntfyURL = ""                           // e.g. https://ntfy.sh/my-topic
    var webhookURL = ""                        // JSON_URL
    var appriseURLs = ""                       // APPRISE (one URL per line, needs `apprise` CLI)

    // Tool paths (empty = auto-detect)
    var makemkvconPath = ""
    var handbrakeCLIPath = ""
    var ffmpegPath = ""

    /// Link to the web interface including the access token.
    var webInterfaceURL: URL? {
        guard !webServerToken.isEmpty else { return nil }
        var c = URLComponents()
        c.scheme = "http"
        c.host = webServerAllowRemote ? LocalHost.bonjourName : "localhost"
        c.port = webServerPort
        c.path = "/"
        c.queryItems = [URLQueryItem(name: "token", value: webServerToken)]
        return c.url
    }

    static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Decodes a stored config on top of the defaults, so options added in newer
    /// versions never invalidate an older config file.
    static func decodeMerged(from data: Data) throws -> AppConfig {
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppConfig())) as? [String: Any] ?? [:]
        let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let merged = defaults.merging(stored) { _, new in new }
        var config = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: merged))
        config.migrateFFmpegArguments(stored)
        config.migrateAppName()
        return config
    }

    /// Up to 1.0.0 Beta 5 the notification titles spelled the app "MacRipper". Titles the user changed stay as they are.
    private mutating func migrateAppName() {
        let defaults = AppConfig()
        for title in [\AppConfig.templateRipStartedTitle, \.templateFinishedTitle, \.templateFailedTitle]
        where self[keyPath: title] == defaults[keyPath: title].replacingOccurrences(of: "macRipper", with: "MacRipper") {
            self[keyPath: title] = defaults[keyPath: title]
        }
    }

    /// Up to 1.0.0 Beta 3 FFmpeg had a single argument field. Changed arguments become a custom preset.
    private mutating func migrateFFmpegArguments(_ stored: [String: Any]) {
        let oldDefault = "-map 0 -c:v libx265 -crf 22 -preset medium -c:a copy -c:s copy"
        guard stored["ffmpegPresetDVD"] == nil, let args = stored["ffmpegArgs"] as? String,
              !args.trimmingCharacters(in: .whitespaces).isEmpty, args != oldDefault else { return }
        let preset = CustomPreset(name: "My FFmpeg Settings", transcoder: .ffmpeg, arguments: args)
        customPresets.append(preset)
        ffmpegPresetDVD = preset.reference
        ffmpegPresetBD = preset.reference
    }
}
