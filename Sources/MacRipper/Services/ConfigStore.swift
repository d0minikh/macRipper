import Foundation
import Combine
import Security

/// Persists the configuration. Secrets (API keys, tokens, notification URLs) live in the Keychain;
/// config.json only holds the non-sensitive options.
@MainActor
final class ConfigStore: ObservableObject {
    @Published var config: AppConfig
    /// False until the Keychain has been read. Reading can show a permission dialog (e.g. after an
    /// update of an ad-hoc signed build), so it runs in the background and never blocks the UI.
    @Published private(set) var secretsLoaded = false
    /// Set when the Keychain could not be read or written; Settings shows it.
    @Published private(set) var keychainProblem: KeychainProblem?
    enum KeychainProblem: Equatable { case reading, writing }

    private var cancellable: AnyCancellable?
    /// What the Keychain holds; nil when that is unknown after a failed write, so the next change writes again.
    private var savedSecrets: [String: String]? = [:]
    /// Secrets still in an older config.json. They stay there until the Keychain has them.
    private var fileSecrets: [String: String] = [:]
    private let keychainQueue = DispatchQueue(label: "macRipper.keychain")
    private let loadSecrets: @Sendable () -> [String: String]?
    private let storeSecrets: @Sendable ([String: String]) -> Bool

    /// Tests pass their own `load` and `store` to simulate a locked Keychain. `load` returns nil when reading failed.
    init(load: @escaping @Sendable () -> [String: String]? = { SecretStore.load() },
         store: @escaping @Sendable ([String: String]) -> Bool = { SecretStore.save($0) }) {
        loadSecrets = load
        storeSecrets = store
        var cfg = AppConfig()
        if let data = try? Data(contentsOf: AppPaths.configFile), let stored = try? AppConfig.decodeMerged(from: data) {
            cfg = stored
            fileSecrets = stored.secrets.filter { !$0.value.isEmpty }
        }
        config = cfg

        cancellable = $config
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] cfg in self?.save(cfg) }

        readKeychain()
    }

    /// Reads the secrets; also called by the button Settings shows after a failure.
    func readKeychain() {
        guard !secretsLoaded else { return }
        let load = loadSecrets
        Task.detached(priority: .userInitiated) {
            let keychain = load()
            await MainActor.run { self.received(keychain) }
        }
    }

    private func received(_ keychain: [String: String]?) {
        guard !secretsLoaded else { return }
        guard let keychain else {
            // Access was denied or the Keychain is locked. What it holds is unknown, so nothing may be written over it:
            // `secretsLoaded` stays false, which keeps `save` away from it and the web interface from making a new token.
            keychainProblem = .reading
            return
        }
        keychainProblem = nil
        savedSecrets = keychain
        // Fill only fields the user has not typed into while the Keychain was being read.
        for (key, value) in keychain where !value.isEmpty {
            if let path = AppConfig.secretKeys[key], config[keyPath: path].isEmpty { config[keyPath: path] = value }
        }
        secretsLoaded = true
        // Secrets still in an older config.json and keys typed in the meantime move to the Keychain.
        if !fileSecrets.isEmpty || config.secrets.contains(where: { $0.value != keychain[$0.key] ?? "" }) { save(config) }
        fileSecrets = [:]
    }

    private func keychainWritten(_ success: Bool) {
        if !success { savedSecrets = nil }
        keychainProblem = success ? nil : .writing
    }

    /// Tries again to save the secrets after a failure.
    func rewriteKeychain() { save(config) }

    /// Writes pending changes now. Saving is debounced and the Keychain is written in the background, so a
    /// change made right before quitting would be lost otherwise.
    func flush() {
        save(config)
        keychainQueue.sync {}
    }

    private func save(_ cfg: AppConfig) {
        let secrets = cfg.secrets
        if secretsLoaded, secrets != savedSecrets {
            savedSecrets = secrets
            // Serial queue keeps writes in order; a Keychain dialog must not freeze the UI.
            let store = storeSecrets
            keychainQueue.async { [weak self] in
                let success = store(secrets)
                Task { @MainActor in self?.keychainWritten(success) }
            }
        }
        var stripped = cfg
        // Secrets of an old config file stay on disk until the Keychain has them; newly typed ones never go there.
        for key in AppConfig.secretKeys.keys { stripped.setSecret(key, secretsLoaded ? "" : fileSecrets[key] ?? "") }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(stripped) { try? AppPaths.writePrivate(data, to: AppPaths.configFile) }
    }
}

extension AppConfig {
    static let secretKeys: [String: WritableKeyPath<AppConfig, String>] = [
        "omdbAPIKey": \.omdbAPIKey, "tmdbAPIKey": \.tmdbAPIKey,
        "pushoverUserKey": \.pushoverUserKey, "pushoverAppToken": \.pushoverAppToken,
        "pushbulletKey": \.pushbulletKey, "iftttKey": \.iftttKey, "ntfyURL": \.ntfyURL,
        "webhookURL": \.webhookURL, "appriseURLs": \.appriseURLs, "webServerToken": \.webServerToken,
    ]

    var secrets: [String: String] { Self.secretKeys.mapValues { self[keyPath: $0] } }

    mutating func setSecret(_ key: String, _ value: String) {
        if let path = Self.secretKeys[key] { self[keyPath: path] = value }
    }
}

/// All secrets as one JSON blob in a single generic password item.
enum SecretStore {
    // Isolated runs (tests, debug hooks) get their own item, like their own data folder.
    // The spelling stays as it is: under another name the stored keys would not be found.
    private static let service = AppPaths.isolated ? "local.macripper.MacRipper.debug" : "local.macripper.MacRipper"
    private static let account = "settings"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// The stored secrets, empty if there are none yet, or nil when the Keychain could not be read (access denied,
    /// locked). The difference matters: writing after a failed read would replace secrets that are still there.
    static func load() -> [String: String]? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &result) {
        case errSecSuccess:
            // Unreadable contents cannot be recovered, so they count as empty.
            return (result as? Data).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        case errSecItemNotFound: return [:]
        default: return nil
        }
    }

    @discardableResult
    static func save(_ secrets: [String: String]) -> Bool {
        let nonEmpty = secrets.filter { !$0.value.isEmpty }
        if nonEmpty.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let data = try? JSONEncoder().encode(nonEmpty) else { return false }
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { $1 } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
}

/// Limits how many transcodes run at the same time (ARM: MAX_CONCURRENT_TRANSCODES).
actor TranscodeLimiter {
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    /// Waits for a free slot. Throws `CancellationError` if the job is abandoned while waiting,
    /// so it does not sit in the queue until another transcode finishes.
    func acquire(limit: Int) async throws {
        if running < max(1, limit) { running += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { cont.resume(throwing: CancellationError()) } else { waiters.append((id, cont)) }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(throwing: CancellationError())
    }

    func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().continuation.resume() }
    }
}
