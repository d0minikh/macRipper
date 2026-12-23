import Foundation
import Testing
@testable import MacRipper

@MainActor
@Suite struct UpdateCheckerTests {
    private final class Counter: @unchecked Sendable { var fetches = 0; var notified: [String] = [] }

    private func checker(tag: String, current: String = "1.0.0", defaults: UserDefaults, counter: Counter,
                         fails: Bool = false, delivers: Bool = true, interval: UpdateInterval = .daily,
                         channel: UpdateChannel = .stable) -> UpdateChecker {
        let store = ConfigStore()
        store.config.updateInterval = interval
        store.config.updateChannel = channel
        return UpdateChecker(configStore: store, currentVersion: AppVersion(current)!, defaults: defaults,
                             fetch: { channel in
                                 counter.fetches += 1
                                 if fails { throw URLError(.notConnectedToInternet) }
                                 let release = #"{"tag_name":"\#(tag)","draft":false}"#
                                 return Data((channel == .beta ? "[\(release)]" : release).utf8)
                             },
                             notify: { counter.notified.append($0.version.text); return delivers })
    }

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let name = "UpdateCheckerTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    @Test func acceptsOnlyKnownVersionFormats() {
        #expect(AppVersion(tag: "v1.2.0")?.text == "1.2.0")
        #expect(AppVersion(tag: "1.10")?.text == "1.10")
        #expect(AppVersion(tag: "v1.0.0-beta.6")?.isPrerelease == true)
        for tag in ["", "v", "v2", "v1.0.0-beta", "v1.0.0-beta.1/../x", "v1.0/../../../other", "v1.0?x=1", "v1.0\n",
                    "latest", "v1..0"] {
            #expect(AppVersion(tag: tag) == nil, "\(tag)")
        }
    }

    @Test func ordersPrereleasesBeforeTheFinishedVersion() throws {
        let ordered = try ["0.9", "1.0.0-alpha.2", "1.0.0-beta.2", "1.0.0-beta.10", "1.0.0-rc.1", "1.0.0", "1.0.1-beta.1",
                           "1.0.1", "1.2", "1.10.0"].map { try #require(AppVersion($0)) }
        #expect(ordered.shuffled().sorted().map(\.text) == ordered.map(\.text))
        #expect(AppVersion("1.2") == AppVersion("1.2.0"))
    }

    @Test func readsTheStableRelease() throws {
        let release = try UpdateChecker.parse(Data(#"{"tag_name":"v1.1.0","html_url":"https://example.com"}"#.utf8),
                                              channel: .stable)
        #expect(release.page.absoluteString == "https://github.com/d0minikh/macRipper/releases/tag/v1.1.0")
        for json in [#"{"tag_name":"v1.1.0","prerelease":true}"#, #"{"tag_name":"v1.1.0-beta.1"}"#,
                     #"{"tag_name":"v1.1.0","draft":true}"#, "{}", "<html>"] {
            #expect(throws: (any Error).self) { try UpdateChecker.parse(Data(json.utf8), channel: .stable) }
        }
    }

    @Test func betaTakesTheNewestOfAllReleases() throws {
        func newest(_ tags: [String]) throws -> String {
            let json = tags.map { #"{"tag_name":"\#($0)","prerelease":\#($0.contains("-"))}"# }.joined(separator: ",")
            return try UpdateChecker.parse(Data("[\(json)]".utf8), channel: .beta).version.text
        }
        // A fix for an older version may be published after a beta, so the order of the list does not count.
        #expect(try newest(["v1.0.1", "v1.1.0-beta.2", "v1.1.0-beta.1", "something"]) == "1.1.0-beta.2")
        #expect(try newest(["v1.1.0-beta.2", "v1.1.0"]) == "1.1.0")
        #expect(throws: (any Error).self) { try newest([]) }
    }

    @Test(arguments: [(UpdateInterval.daily, 1.0), (.weekly, 7), (.monthly, 30)])
    func checksInTheChosenInterval(interval: UpdateInterval, days: Double) async throws {
        try await withDefaults { defaults in
            let counter = Counter(), now = Date()
            let updates = checker(tag: "v1.0.0", defaults: defaults, counter: counter, interval: interval)
            await updates.checkIfDue(now: now)
            await updates.checkIfDue(now: now.addingTimeInterval(days * 86_400 - 6 * 3600))
            #expect(counter.fetches == 1)
            await updates.checkIfDue(now: now.addingTimeInterval(days * 86_400))
            #expect(counter.fetches == 2)
        }
    }

    @Test func neverChecksWhenOff() async throws {
        try await withDefaults { defaults in
            let counter = Counter()
            await checker(tag: "v1.1.0", defaults: defaults, counter: counter, interval: .off).checkIfDue()
            #expect(counter.fetches == 0)
        }
    }

    @Test func betaBuildsLearnAboutBetasAndTheFinishedVersion() async throws {
        for (tag, channel, found) in [("v1.1.0-beta.2", UpdateChannel.beta, "1.1.0-beta.2"), ("v1.1.0", .beta, "1.1.0"),
                                      ("v1.1.0", .stable, "1.1.0"), ("v1.0.0", .stable, nil)] {
            try await withDefaults { defaults in
                let updates = checker(tag: tag, current: "1.1.0-beta.1", defaults: defaults, counter: Counter(), channel: channel)
                await updates.checkIfDue()
                #expect(updates.available?.version.text == found)
            }
        }
    }

    @Test func leavingBetaForgetsTheFoundBeta() async throws {
        try await withDefaults { defaults in
            await checker(tag: "v1.1.0-beta.1", defaults: defaults, counter: Counter(), channel: .beta).checkIfDue()
            let stable = checker(tag: "v1.0.0", defaults: defaults, counter: Counter())
            stable.restoreFound()
            #expect(stable.available == nil)
        }
    }

    @Test func asksAgainWhenTheChannelChangesDuringACheck() async throws {
        try await withDefaults { defaults in
            let store = ConfigStore()
            store.config.updateInterval = .daily
            store.config.updateChannel = .beta
            let updates = UpdateChecker(configStore: store, currentVersion: AppVersion("1.0.0")!, defaults: defaults,
                                        fetch: { channel in
                                            await MainActor.run { store.config.updateChannel = .stable }
                                            return Data((channel == .beta ? #"[{"tag_name":"v2.0.0-beta.1"}]"#
                                                         : #"{"tag_name":"v1.1.0"}"#).utf8)
                                        }, notify: { _ in true })
            await updates.checkIfDue()
            #expect(updates.available?.version.text == "1.1.0")
        }
    }

    @Test func notifiesOncePerVersionAndChecksOnceADay() async throws {
        try await withDefaults { defaults in
            let counter = Counter(), now = Date()
            let updates = checker(tag: "v1.1.0", defaults: defaults, counter: counter)
            await updates.checkIfDue(now: now)
            #expect(updates.available?.version.text == "1.1.0")
            await updates.checkIfDue(now: now.addingTimeInterval(3600))
            #expect(counter.fetches == 1)
            await updates.checkIfDue(now: now.addingTimeInterval(86_400))
            #expect(counter.fetches == 2)
            #expect(counter.notified == ["1.1.0"])
        }
    }

    @Test func staysQuietWithoutANewerVersion() async throws {
        for tag in ["v1.0.0", "v0.9.0"] {
            try await withDefaults { defaults in
                let counter = Counter()
                let updates = checker(tag: tag, defaults: defaults, counter: counter)
                await updates.checkIfDue()
                #expect(updates.available == nil)
                #expect(counter.notified.isEmpty)
            }
        }
    }

    @Test func triesAgainAfterFailures() async throws {
        try await withDefaults { defaults in
            let counter = Counter()
            let offline = checker(tag: "v1.1.0", defaults: defaults, counter: counter, fails: true)
            await offline.checkIfDue()
            await offline.checkIfDue()
            #expect(counter.fetches == 2)
            // A notification macOS did not accept is sent again with the next check.
            let now = Date()
            let muted = checker(tag: "v1.1.0", defaults: defaults, counter: counter, delivers: false)
            await muted.checkIfDue(now: now)
            await muted.checkIfDue(now: now.addingTimeInterval(86_400))
            #expect(counter.notified.count == 2)
        }
    }

    @Test func skipsOnlyTheChosenVersion() async throws {
        try await withDefaults { defaults in
            let counter = Counter(), now = Date()
            let updates = checker(tag: "v1.1.0", defaults: defaults, counter: counter)
            await updates.checkIfDue(now: now)
            updates.skip(try #require(updates.available))
            updates.restoreFound()
            await updates.checkIfDue(now: now.addingTimeInterval(86_400))
            #expect(updates.available == nil)
            let next = checker(tag: "v1.2.0", defaults: defaults, counter: counter)
            await next.checkIfDue(now: now.addingTimeInterval(2 * 86_400))
            #expect(next.available?.version.text == "1.2.0")
        }
    }

    @Test func remembersTheVersionUntilItIsInstalled() async throws {
        try await withDefaults { defaults in
            let counter = Counter()
            await checker(tag: "v1.1.0", defaults: defaults, counter: counter).checkIfDue()
            let relaunched = checker(tag: "v1.1.0", defaults: defaults, counter: counter)
            relaunched.restoreFound()
            #expect(relaunched.available?.version.text == "1.1.0")
            let updated = checker(tag: "v1.1.0", current: "1.1.0", defaults: defaults, counter: counter)
            updated.restoreFound()
            #expect(updated.available == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRIPPER_NETWORK_TESTS"] == "1"), arguments: UpdateChannel.allCases)
    func readsTheLatestReleaseFromGitHub(channel: UpdateChannel) async throws {
        let release = try UpdateChecker.parse(try await UpdateChecker.fetchReleases(channel), channel: channel)
        #expect(release.version >= AppVersion("1.0.0")!)
    }

    @Test func onlyUpdateNotificationsOpenAPage() {
        #expect(UpdateChecker.page(forNotification: "app-update-1.1.0")?.lastPathComponent == "v1.1.0")
        #expect(UpdateChecker.page(forNotification: "app-update-../x") == nil)
        #expect(UpdateChecker.page(forNotification: UUID().uuidString) == nil)
    }
}
