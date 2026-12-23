import AppKit
import Combine
import UserNotifications

/// A version like 1.2.0 or 1.2.0-beta.3. A pre-release comes before the finished version with the same number.
struct AppVersion: Comparable, Sendable {
    let text: String
    private let numbers: [Int]
    private let stage: String?
    private let stageNumber: Int

    var isPrerelease: Bool { stage != nil }

    /// Anything else is refused, because the version becomes part of a link.
    init?(_ text: String) {
        guard text.count <= 30,
              let match = text.wholeMatch(of: #/([0-9]+(?:\.[0-9]+){1,3})(?:-(alpha|beta|rc)\.([0-9]+))?/#) else { return nil }
        self.text = text
        numbers = match.1.split(separator: ".").compactMap { Int($0) }
        stage = match.2.map(String.init)
        stageNumber = match.3.flatMap { Int($0) } ?? 0
    }

    /// "v1.2.0" → 1.2.0
    init?(tag: String) { self.init(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag) }

    /// Missing numbers count as zero; the stages happen to be in alphabetical order.
    private var sortKey: [Int] { numbers + Array(repeating: 0, count: max(0, 4 - numbers.count)) }

    static func == (a: Self, b: Self) -> Bool { !(a < b) && !(b < a) }

    static func < (a: Self, b: Self) -> Bool {
        if a.sortKey != b.sortKey { return a.sortKey.lexicographicallyPrecedes(b.sortKey) }
        switch (a.stage, b.stage) {
        case (nil, _): return false
        case (_?, nil): return true
        case (let x?, let y?): return x == y ? a.stageNumber < b.stageNumber : x < y
        }
    }
}

/// Tells the user about new macRipper versions on GitHub. It only links to the release page; nothing is downloaded
/// or installed.
@MainActor
final class UpdateChecker: ObservableObject {
    struct Release: Equatable, Sendable {
        let version: AppVersion

        /// Built from the checked version instead of taken from the answer, so it always leads to macRipper's releases.
        var page: URL { UpdateChecker.releases.appendingPathComponent("tag/v\(version.text)") }
    }

    nonisolated static let releases = URL(string: "https://github.com/d0minikh/macRipper/releases")!
    nonisolated private static let notificationPrefix = "app-update-"

    /// The newer version the sidebar points to; nil if there is none or the user skipped it.
    @Published private(set) var available: Release?
    @Published private(set) var checking = false

    let currentVersion: AppVersion
    private let configStore: ConfigStore
    private let defaults: UserDefaults
    private let fetch: @Sendable (UpdateChannel) async throws -> Data
    private let notify: @MainActor (Release) async -> Bool
    private var scheduler: NSBackgroundActivityScheduler?
    private var cancellable: AnyCancellable?
    private var channel: UpdateChannel?

    private enum Key {
        static let lastCheck = "updateLastCheck"
        static let found = "updateFoundVersion"
        static let notified = "updateNotifiedVersion"
        static let skipped = "updateSkippedVersion"
    }

    init(configStore: ConfigStore, currentVersion: AppVersion = UpdateChecker.bundleVersion,
         defaults: UserDefaults = .standard,
         fetch: @escaping @Sendable (UpdateChannel) async throws -> Data = { try await UpdateChecker.fetchReleases($0) },
         notify: @escaping @MainActor (Release) async -> Bool = UpdateChecker.postNotification) {
        self.configStore = configStore
        self.currentVersion = currentVersion
        self.defaults = defaults
        self.fetch = fetch
        self.notify = notify
    }

    /// The version number only holds "1.2.0"; what makes it a beta ("beta.3") is in a key of its own.
    nonisolated static var bundleVersion: AppVersion {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        let prerelease = Bundle.main.object(forInfoDictionaryKey: "MacRipperPrerelease") as? String ?? ""
        return AppVersion(prerelease.isEmpty ? version : "\(version)-\(prerelease)") ?? AppVersion(version) ?? AppVersion("0.0")!
    }

    // MARK: - Automatic checks

    /// Checks now if it is time, then looks every few hours whether the chosen interval has passed.
    func start() {
        guard !AppPaths.isolated else { return }
        cancellable = configStore.$config
            .map { Schedule(interval: $0.updateInterval, channel: $0.updateChannel) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.apply($0) }
    }

    private struct Schedule: Equatable {
        let interval: UpdateInterval
        let channel: UpdateChannel
    }

    private func apply(_ schedule: Schedule) {
        scheduler?.invalidate()
        scheduler = nil
        available = nil
        if let channel, channel != schedule.channel { forgetLastCheck() }
        channel = schedule.channel
        guard schedule.interval != .off else { return }
        restoreFound()
        Task { await checkIfDue() }
        let scheduler = NSBackgroundActivityScheduler(identifier: "de.macripper.macRipper.update-check")
        scheduler.repeats = true
        scheduler.interval = 6 * 3600
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.checkIfDue()
                completion(.finished)
            }
        }
        self.scheduler = scheduler
    }

    /// Shows the version found by an earlier check again, without asking GitHub on every launch.
    func restoreFound() {
        guard let version = defaults.string(forKey: Key.found).flatMap({ AppVersion($0) }), version > currentVersion,
              !version.isPrerelease || configStore.config.updateChannel == .beta,
              version.text != defaults.string(forKey: Key.skipped) else { return }
        available = Release(version: version)
    }

    /// The other channel may have a different newest version, so the next check does not wait for the interval.
    func forgetLastCheck() { defaults.removeObject(forKey: Key.lastCheck) }

    func checkIfDue(now: Date = Date()) async {
        guard let interval = configStore.config.updateInterval.seconds else { return }
        // abs: a clock that was set back must not stop the checks.
        if let last = defaults.object(forKey: Key.lastCheck) as? Date, abs(now.timeIntervalSince(last)) < interval { return }
        // Without a connection the next scheduled check tries again.
        guard !checking, let release = try? await latest(now: now), release.version > currentVersion,
              release.version.text != defaults.string(forKey: Key.skipped) else { return }
        available = release
        // One notification per version; the sidebar keeps showing it.
        guard configStore.config.notifyLocal, defaults.string(forKey: Key.notified) != release.version.text else { return }
        if await notify(release) { defaults.set(release.version.text, forKey: Key.notified) }
    }

    func skip(_ release: Release) {
        defaults.set(release.version.text, forKey: Key.skipped)
        available = nil
    }

    // MARK: - Check for Updates…

    /// The menu command: always asks GitHub and always answers, even for a skipped version.
    func checkNow() async {
        guard !checking else { return }
        let alert = NSAlert()
        do {
            let release = try await latest()
            guard release.version > currentVersion else {
                available = nil
                alert.messageText = "macRipper is up to date"
                alert.informativeText = configStore.config.updateChannel == .beta
                    ? "There is no version or beta newer than \(currentVersion.text)."
                    : "There is no stable version newer than \(currentVersion.text)."
                alert.runModal()
                return
            }
            available = release
            defaults.set(release.version.text, forKey: Key.notified)
            alert.messageText = "macRipper \(release.version.text) is available"
            alert.informativeText = "You have version \(currentVersion.text). The release page has the download and shows what is new."
            alert.addButton(withTitle: "Open Release Page")
            alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Skip This Version")
            switch alert.runModal() {
            case .alertFirstButtonReturn: NSWorkspace.shared.open(release.page)
            case .alertThirdButtonReturn: skip(release)
            default: break
            }
        } catch {
            alert.alertStyle = .warning
            alert.messageText = "Could not check for updates"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    // MARK: - Latest release

    private func latest(now: Date = Date()) async throws -> Release {
        checking = true
        defer { checking = false }
        while true {
            let channel = configStore.config.updateChannel
            let release = try Self.parse(try await fetch(channel), channel: channel)
            // Ask again if the user switched the channel in the meantime.
            guard channel == configStore.config.updateChannel else { continue }
            defaults.set(now, forKey: Key.lastCheck)
            defaults.set(release.version.text, forKey: Key.found)
            return release
        }
    }

    /// The newest release of the channel. Stable gets a single release from GitHub, Beta a list of all kinds.
    nonisolated static func parse(_ data: Data, channel: UpdateChannel) throws -> Release {
        struct Answer: Decodable {
            let tag_name: String
            let draft: Bool?
            let prerelease: Bool?
        }
        let decoder = JSONDecoder()
        let answers = channel == .beta ? try? decoder.decode([Answer].self, from: data)
            : (try? decoder.decode(Answer.self, from: data)).map { [$0] }
        let versions = (answers ?? []).filter { $0.draft != true && (channel == .beta || $0.prerelease != true) }
            .compactMap { AppVersion(tag: $0.tag_name) }
            .filter { channel == .beta || !$0.isPrerelease }
        guard let newest = versions.max() else { throw RipError.failed("GitHub sent an unexpected answer.") }
        return Release(version: newest)
    }

    nonisolated static func fetchReleases(_ channel: UpdateChannel) async throws -> Data {
        // "latest" leaves out drafts and pre-releases.
        let feed = URL(string: "https://api.github.com/repos/d0minikh/macRipper/releases"
                       + (channel == .beta ? "?per_page=20" : "/latest"))!
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("macRipper", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw RipError.failed("GitHub answered with HTTP \(http.statusCode). Try again later.")
        }
        return data
    }

    // MARK: - Notification

    static func postNotification(_ release: Release) async -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        let content = UNMutableNotificationContent()
        content.title = "macRipper \(release.version.text) is available"
        content.body = "Click to open the release page."
        content.sound = .default
        let request = UNNotificationRequest(identifier: notificationPrefix + release.version.text, content: content, trigger: nil)
        return (try? await UNUserNotificationCenter.current().add(request)) != nil
    }

    /// The page to open for a clicked notification; nil for job notifications.
    nonisolated static func page(forNotification identifier: String) -> URL? {
        guard identifier.hasPrefix(notificationPrefix) else { return nil }
        return AppVersion(String(identifier.dropFirst(notificationPrefix.count))).map { Release(version: $0).page }
    }

    #if DEBUG
    func showForDebugging(_ version: String) { available = AppVersion(version).map { Release(version: $0) } }
    #endif
}
