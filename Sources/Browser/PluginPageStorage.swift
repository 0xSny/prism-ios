import Foundation

/// Native backing store for `prismPage.storage`.
///
/// It used to live in the visited site's `localStorage` under `__prism_ps_<pluginId>:` keys, which
/// left a persistent, attributable marker on every site and let the site read plugin data. Values
/// now live here, keyed by identity → plugin → origin → key, sealed at rest with the device key.
/// Values are the JSON strings produced in the page (`JSON.stringify`), stored verbatim.
/// Private-tab namespaces are kept in memory only.
final class PluginPageStorageStore: @unchecked Sendable {
    static let shared = PluginPageStorageStore()

    static let privateNamespacePrefix = "~private~"
    static let maxValueBytes = 256 * 1024
    static let maxPluginBytes = 2 * 1024 * 1024
    /// Above this size the snapshot is not embedded in the content script (it is loaded async instead).
    static let maxEmbeddedSnapshotBytes = 256 * 1024

    // namespace (profile or private) → pluginId → origin → key → JSON string
    private var data: [String: [String: [String: [String: String]]]] = [:]
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "prism.plugin.pagestorage", qos: .utility)
    private var persistScheduled = false
    private let fileURL: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("plugin-page-storage.bin")
        if let raw = try? Data(contentsOf: fileURL) {
            let plain = CryptoVault.isSealedLocal(raw) ? CryptoVault.openLocal(raw) : raw
            if let plain,
               let decoded = try? JSONDecoder().decode([String: [String: [String: [String: String]]]].self, from: plain) {
                data = decoded
            }
        }
    }

    static func namespace(profileId: String, isPrivate: Bool) -> String {
        isPrivate ? privateNamespacePrefix + profileId : profileId
    }

    /// All origins for one plugin in one namespace (embedded into the plugin's isolated world).
    func snapshot(namespace: String, pluginId: String) -> [String: [String: String]] {
        lock.lock()
        defer { lock.unlock() }
        return data[namespace]?[pluginId] ?? [:]
    }

    func entries(namespace: String, pluginId: String, origin: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return data[namespace]?[pluginId]?[origin] ?? [:]
    }

    /// Returns false when the value is too large or the plugin's quota would be exceeded.
    @discardableResult
    func set(namespace: String, pluginId: String, origin: String, key: String, json: String?) -> Bool {
        lock.lock()
        var plugin = data[namespace]?[pluginId] ?? [:]
        var site = plugin[origin] ?? [:]
        if let json {
            guard json.utf8.count <= Self.maxValueBytes, key.utf8.count <= 1024 else {
                lock.unlock()
                return false
            }
            site[key] = json
        } else {
            site.removeValue(forKey: key)
        }
        if site.isEmpty { plugin.removeValue(forKey: origin) } else { plugin[origin] = site }
        if json != nil {
            let total = plugin.values.reduce(0) { acc, s in
                acc + s.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
            }
            guard total <= Self.maxPluginBytes else {
                lock.unlock()
                return false
            }
        }
        var ns = data[namespace] ?? [:]
        if plugin.isEmpty { ns.removeValue(forKey: pluginId) } else { ns[pluginId] = plugin }
        if ns.isEmpty { data.removeValue(forKey: namespace) } else { data[namespace] = ns }
        lock.unlock()
        if !namespace.hasPrefix(Self.privateNamespacePrefix) {
            schedulePersist()
        }
        return true
    }

    /// Drops every private-tab namespace (called when the private data store is reset).
    func clearPrivateNamespaces() {
        lock.lock()
        data = data.filter { !$0.key.hasPrefix(Self.privateNamespacePrefix) }
        lock.unlock()
    }

    /// Removes one plugin's data from every identity (plugin uninstalled).
    func removePlugin(_ pluginId: String) {
        lock.lock()
        for key in Array(data.keys) {
            data[key]?.removeValue(forKey: pluginId)
            if data[key]?.isEmpty == true { data.removeValue(forKey: key) }
        }
        lock.unlock()
        schedulePersist()
    }

    private func schedulePersist() {
        lock.lock()
        if persistScheduled {
            lock.unlock()
            return
        }
        persistScheduled = true
        lock.unlock()
        ioQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.writeSnapshot()
        }
    }

    func flushPending() {
        ioQueue.sync { self.writeSnapshot() }
    }

    private func writeSnapshot() {
        lock.lock()
        persistScheduled = false
        let persistable = data.filter { !$0.key.hasPrefix(Self.privateNamespacePrefix) }
        lock.unlock()
        guard let json = try? JSONEncoder().encode(persistable) else { return }
        // Never fall back to plaintext: plugin data may be sensitive.
        guard let sealed = CryptoVault.sealLocal(json) else { return }
        try? sealed.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
