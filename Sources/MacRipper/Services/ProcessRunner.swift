import Foundation

struct ProcessError: LocalizedError {
    let command: String
    let status: Int32
    let tail: String
    var errorDescription: String? {
        "\((command as NSString).lastPathComponent) exited with code \(status)\(tail.isEmpty ? "" : ": \(tail)")"
    }
}

/// Runs external tools (makemkvcon, HandBrakeCLI, ffmpeg …), streams their output line by
/// line (splitting on both \n and \r so progress updates arrive live) and supports cancellation.
final class ProcessRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var _cancelled = false
    private var _timedOut = false
    /// Read from other threads (e.g. the raw disc copy loop), so always under the lock.
    var cancelled: Bool { lock.withLock { _cancelled } }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        _cancelled = true
        if let p = process, p.isRunning {
            p.interrupt()
            // Force-kill only if this very process is still running; its PID may be reused otherwise.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }

    /// `redacting` lists arguments (API keys, notification URLs with tokens …) that are masked in the logged command.
    /// `timeout` stops a tool that must not hold up the job (a notification service that never answers).
    @discardableResult
    func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:], log: JobLogger? = nil,
             redacting secrets: Set<String> = [], timeout: TimeInterval? = nil,
             onLine: ((String) -> Void)? = nil) async throws -> String {
        if cancelled { throw CancellationError() }
        log?.write("$ \(executable) \(Self.loggedArguments(arguments, redacting: secrets))")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Tools.searchPath
        env.merge(environment) { _, new in new }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        // A cancel that arrives before the process exists must still stop it, so this is checked under the lock.
        let alreadyCancelled = lock.withLock { () -> Bool in
            process = p
            return _cancelled
        }
        if alreadyCancelled { throw CancellationError() }

        let collector = OutputCollector(onLine: onLine, log: log, secrets: secrets)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                // Done when the process has exited and its output is read to the end. A single reader keeps the
                // chunks in order; a readability handler plus a final read could hand them over interleaved.
                let finished = DispatchGroup()
                finished.enter()
                p.terminationHandler = { _ in finished.leave() }
                do {
                    try p.run()
                } catch {
                    p.terminationHandler = nil
                    cont.resume(throwing: error)
                    return
                }
                // cancel() skips a process that was not running yet; calling it again also arms the force-kill.
                if self.cancelled { self.cancel() }
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        guard p.isRunning else { return }
                        self.lock.withLock { self._timedOut = true }
                        self.cancel()
                    }
                }
                finished.enter()
                // A GCD thread, not a task: the blocking read lasts as long as the tool runs (hours for an encode)
                // and must not hold one of the few threads of Swift's cooperative pool.
                // RawIO returns each piece of output as soon as the tool prints it, so progress is shown live.
                let output = pipe.fileHandleForReading
                DispatchQueue.global(qos: .utility).async {
                    _ = try? RawIO.forEachChunk(output.fileDescriptor, size: 64 * 1024) { chunk in
                        collector.feed(chunk)
                        return true
                    }
                    finished.leave()
                }
                finished.notify(queue: .global(qos: .utility)) { cont.resume() }
            }
        } onCancel: { self.cancel() }

        try? pipe.fileHandleForReading.close()
        collector.flush()

        if let timeout, lock.withLock({ _timedOut }) {
            throw ProcessError(command: executable, status: p.terminationStatus,
                               tail: "no answer within \(Int(timeout)) seconds")
        }
        if cancelled || Task.isCancelled { throw CancellationError() }
        guard p.terminationStatus == 0 else {
            throw ProcessError(command: executable, status: p.terminationStatus,
                               tail: collector.lastLines.suffix(3).joined(separator: " | "))
        }
        return collector.output
    }

    /// The command line as written to the log: secrets masked, arguments with spaces quoted.
    static func loggedArguments(_ arguments: [String], redacting secrets: Set<String>) -> String {
        arguments.map { argument in
            if secrets.contains(argument) { return mask }
            return argument.contains(" ") ? "\"\(argument)\"" : argument
        }
        .joined(separator: " ")
    }

    static let mask = "••••••"
}

/// Splits a tool's output into lines.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var line: [UInt8] = []   // the line that is still being printed
    private let secrets: [String]
    private(set) var output = ""
    private(set) var lastLines: [String] = []
    let onLine: ((String) -> Void)?
    let log: JobLogger?

    /// `secrets` are masked in every line: tools like Apprise repeat the address they were given in their messages.
    init(onLine: ((String) -> Void)?, log: JobLogger?, secrets: Set<String> = []) {
        self.onLine = onLine
        self.log = log
        // The longest first, in case one secret is part of another.
        self.secrets = secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    }

    /// Only the new bytes are searched for line ends, however long the current line already is.
    func feed(_ chunk: UnsafeRawBufferPointer) {
        lock.lock(); defer { lock.unlock() }
        var start = 0
        for i in 0..<chunk.count where chunk[i] == 0x0A || chunk[i] == 0x0D {
            line.append(contentsOf: chunk[start..<i])
            finishLine()
            start = i + 1
        }
        line.append(contentsOf: chunk[start..<chunk.count])
        // Output without line ends (binary data) must not grow without limit.
        if line.count > Self.maxLineBytes { finishLine() }
    }

    func flush() {
        lock.lock(); defer { lock.unlock() }
        finishLine()
    }

    private func finishLine() {
        guard !line.isEmpty else { return }
        emit(String(decoding: line, as: UTF8.self))
        line.removeAll(keepingCapacity: true)
    }

    private func emit(_ line: String) {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        for secret in secrets { trimmed = trimmed.replacingOccurrences(of: secret, with: ProcessRunner.mask) }
        lastLines.append(trimmed)
        if lastLines.count > 20 { lastLines.removeFirst() }
        // Progress lines arrive many times per second during long encodes; keep them out of memory and logs.
        if !Self.isProgressNoise(trimmed) {
            // The log file keeps everything; the returned text is capped so a tool that prints without end
            // cannot use up the memory.
            if output.utf8.count < Self.maxOutputBytes { output += trimmed + "\n" }
            log?.write(trimmed)
        }
        onLine?(trimmed)
    }

    static let maxOutputBytes = 32 * 1024 * 1024
    static let maxLineBytes = 1024 * 1024

    /// Progress lines would flood the job log, so they are only passed to the callback.
    static func isProgressNoise(_ line: String) -> Bool {
        line.hasPrefix("PRGV:") || line.hasPrefix("Encoding: task") || line.hasPrefix("out_time")
            || line.hasPrefix("frame=") || line.hasPrefix("progress=")
    }
}

/// Simple per-job log file, viewable in the app (ARM: "View logs").
final class JobLogger: @unchecked Sendable {
    let url: URL
    private let handle: FileHandle?
    private let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    init(url: URL) {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            // Logs name the user's files and folders, so only the user can read them.
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    deinit { try? handle?.close() }

    func write(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "[\(Self.formatter.string(from: Date()))] \(message)\n"
        // The throwing API: the old `write(_:)` raises an Objective-C exception on a full disk, which ended the app
        // in the middle of a rip. A log line that cannot be written is not worth a crash.
        try? handle?.write(contentsOf: Data(line.utf8))
    }
}
