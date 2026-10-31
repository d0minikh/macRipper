import Foundation
import Testing
@testable import MacRipper

@Suite struct PresetTests {
    @Test func defaultsAreBuiltInPresets() {
        let cfg = AppConfig()
        #expect(HandBrakePresets.all.contains(cfg.handbrakePresetDVD))
        #expect(HandBrakePresets.all.contains(cfg.handbrakePresetBD))
        #expect(FFmpegPresets.all.contains(cfg.ffmpegPresetDVD))
        #expect(FFmpegPresets.all.contains(cfg.ffmpegPresetBD))
        #expect(cfg.ffmpegArguments(bluray: false)
                == ["-map", "0", "-c:v", "libx265", "-preset", "medium", "-crf", "22", "-c:a", "copy", "-c:s", "copy"])
    }

    @Test func iconPlacementMapsToBothFlags() {
        var cfg = AppConfig()
        #expect(cfg.iconPlacement == .both)
        cfg.iconPlacement = .menuBar
        #expect(!cfg.showDockIcon && cfg.showMenuBarIcon)
        cfg.iconPlacement = .dock
        #expect(cfg.showDockIcon && !cfg.showMenuBarIcon)
        #expect(cfg.iconPlacement == .dock)
    }

    @Test func handBrakeArgumentsForEveryKindOfPreset() {
        var cfg = AppConfig()
        cfg.handbrakeExtraArgs = "--subtitle-lang-list deu"
        #expect(cfg.handbrakePresetArguments(bluray: true)
                == ["--preset", "HQ 1080p30 Surround", "--subtitle-lang-list", "deu"])

        let changed = CustomPreset(name: "Small", transcoder: .handbrake, basePreset: "Fast 1080p30",
                                   arguments: "--quality 24")
        let imported = CustomPreset(name: "From GUI", transcoder: .handbrake, importedFile: "abc.json")
        cfg.customPresets = [changed, imported]
        cfg.handbrakePresetDVD = changed.reference
        cfg.handbrakePresetBD = imported.reference
        #expect(cfg.handbrakePresetArguments(bluray: false)
                == ["--preset", "Fast 1080p30", "--quality", "24", "--subtitle-lang-list", "deu"])
        let bd = cfg.handbrakePresetArguments(bluray: true)
        #expect(bd.first == "--preset-import-file")
        #expect(bd[1].hasSuffix("HandBrake Presets/abc.json"))
        #expect(Array(bd[2...]) == ["--preset", "From GUI", "--subtitle-lang-list", "deu"])

        // A deleted custom preset falls back to the default.
        cfg.customPresets = []
        #expect(cfg.handbrakePresetArguments(bluray: false).prefix(2) == ["--preset", "HQ 720p30 Surround"])
    }

    @Test func customFFmpegPreset() {
        var cfg = AppConfig()
        let preset = CustomPreset(name: "Copy", transcoder: .ffmpeg, arguments: "-map 0 -c copy")
        cfg.customPresets = [preset]
        cfg.ffmpegPresetBD = preset.reference
        #expect(cfg.ffmpegArguments(bluray: true) == ["-map", "0", "-c", "copy"])
        #expect(cfg.ffmpegArguments(bluray: false).contains("libx265"))
        #expect(cfg.presetName(preset.reference) == "Copy")
    }

    @Test func oldFFmpegArgumentsBecomeACustomPreset() throws {
        let changed = try AppConfig.decodeMerged(from: Data(#"{"ffmpegArgs": "-c:v libx264 -crf 18"}"#.utf8))
        #expect(changed.customPresets.count == 1)
        #expect(changed.ffmpegArguments(bluray: false) == ["-c:v", "libx264", "-crf", "18"])
        #expect(changed.ffmpegPresetBD == changed.ffmpegPresetDVD)

        let unchanged = try AppConfig.decodeMerged(from: Data(
            #"{"ffmpegArgs": "-map 0 -c:v libx265 -crf 22 -preset medium -c:a copy -c:s copy"}"#.utf8))
        #expect(unchanged.customPresets.isEmpty)
        #expect(unchanged.ffmpegPresetDVD == FFmpegPresets.defaultDVD)

        // Saved again, the new keys exist and nothing is migrated twice.
        let again = try AppConfig.decodeMerged(from: JSONEncoder().encode(changed))
        #expect(again.customPresets == changed.customPresets)
    }

    @Test func readsPresetNamesFromHandBrakeExport() throws {
        let json = #"""
        {"PresetList": [
            {"PresetName": "Movies", "Folder": true, "ChildrenArray": [
                {"PresetName": "Movie 1080p", "Folder": false},
                {"PresetName": "Movie 720p", "Folder": false}]},
            {"PresetName": "Series", "Folder": false}],
         "VersionMajor": 66}
        """#
        #expect(try HandBrakePresets.presetNames(in: Data(json.utf8)) == ["Movie 1080p", "Movie 720p", "Series"])
        #expect(throws: (any Error).self) { try HandBrakePresets.presetNames(in: Data(#"{"PresetList": []}"#.utf8)) }
    }
}
