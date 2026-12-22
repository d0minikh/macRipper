import Foundation

/// Creates an ISO image of data discs (ARM: data disc → ISO).
struct DataRipper {
    let config: AppConfig

    static func mediaSize(_ devicePath: String) async -> Int64 {
        guard let out = try? await ProcessRunner().run("/usr/sbin/diskutil", ["info", "-plist", devicePath]),
              let plist = try? PropertyListSerialization.propertyList(from: Data(out.utf8), format: nil) as? [String: Any]
        else { return 0 }
        return (plist["TotalSize"] as? Int64) ?? (plist["Size"] as? Int64) ?? 0
    }

    func rip(devicePath: String, mountPoint: String?, to output: URL, runner: ProcessRunner, log: JobLogger?,
             onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        if config.dataImageFormat == .rawISO {
            let raw = devicePath.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
            if FileManager.default.isReadableFile(atPath: raw) {
                try await rawCopy(raw, size: await Self.mediaSize(devicePath), to: output, runner: runner, log: log,
                                  onProgress: onProgress)
                return
            }
            log?.write("No read access to \(raw) – creating ISO with hdiutil instead")
        }
        guard let mountPoint else { throw RipError.noMount }
        let base = output.deletingPathExtension()
        try? FileManager.default.removeItem(at: output)
        do {
            try await runner.run("/usr/bin/hdiutil", ["makehybrid", "-puppetstrings", "-iso", "-joliet", "-udf",
                                                      "-o", base.path, mountPoint], log: log) { line in
                if line.hasPrefix("PERCENT:"), let p = Double(line.dropFirst(8)), p >= 0 { onProgress(p / 100) }
            }
        } catch {
            // A half-written image looks like a finished one in the Finder.
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Sector-by-sector copy of the raw device.
    private func rawCopy(_ raw: String, size: Int64, to output: URL, runner: ProcessRunner, log: JobLogger?,
                         onProgress: @escaping @Sendable (Double) -> Void) async throws {
        log?.write("Copying \(raw) → \(output.path) (\(size.formatted(.byteCount(style: .file))))")
        let copy = Task.detached(priority: .utility) {
            var lastReport = Date.distantPast
            try Self.copyBytes(from: raw, to: output) { copied in
                if runner.cancelled || Task.isCancelled { throw CancellationError() }
                if size > 0, Date().timeIntervalSince(lastReport) > 0.5 {
                    lastReport = Date()
                    onProgress(Double(copied) / Double(size))
                }
            }
        }
        do {
            try await copy.value
        } catch {
            // A half-written image looks like a finished one in the Finder.
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Copies a device or file in 1 MB steps with constant memory use, whatever its size. `step` receives the number
    /// of bytes copied so far after each of them; throwing from it stops the copy.
    static func copyBytes(from path: String, to output: URL, step: (Int64) throws -> Void) throws {
        guard let input = FileHandle(forReadingAtPath: path) else { throw RipError.failed("Cannot open \(path)") }
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw RipError.failed("Cannot create \(output.path)")
        }
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }
        var copied: Int64 = 0
        try step(copied)
        // Raw devices can only be read in whole sectors.
        try RawIO.forEachChunk(input.fileDescriptor, size: 2048 * 512) { chunk in
            try RawIO.write(out.fileDescriptor, chunk)
            copied += Int64(chunk.count)
            try step(copied)
            return true
        }
    }
}
