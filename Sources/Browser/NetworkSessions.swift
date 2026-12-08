import Foundation
import Network

/// One URLSession per identity (and per private mode), routed through that identity's proxy.
///
/// Native requests made on behalf of a page or identity (userscript XHR/downloads, plugin
/// network calls, translation, search suggestions, favicons) used to go through
/// `URLSession.shared`, which ignores the identity proxy and exposes the real exit IP.
/// Sessions use an ephemeral configuration so cookies never leak between identities.
final class ProfileNetworkSessions: @unchecked Sendable {
    static let shared = ProfileNetworkSessions()

    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]
    private var active: URLSession?

    private init() {}

    func session(for profile: BrowserProfile, isPrivate: Bool = false) -> URLSession {
        let mode = profile.proxyMode ?? .system
        let rules = mode == .custom ? profile.proxyRules.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let scope = "\(profile.id)|\(isPrivate ? "p" : "n")|"
        let key = scope + "\(mode.rawValue)|\(rules)"

        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[key] {
            return existing
        }
        // Proxy settings for this identity changed: retire the old session.
        for (staleKey, staleSession) in sessions where staleKey.hasPrefix(scope) {
            staleSession.finishTasksAndInvalidate()
            sessions.removeValue(forKey: staleKey)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        if mode == .custom, let proxy = ProfileDataStoreRegistry.buildProxyConfiguration(from: rules) {
            cfg.proxyConfigurations = [proxy]
        }
        let created = URLSession(configuration: cfg)
        sessions[key] = created
        return created
    }

    /// Records the session of the identity shown in the active tab.
    func setActive(_ profile: BrowserProfile, isPrivate: Bool) {
        let resolved = session(for: profile, isPrivate: isPrivate)
        lock.lock()
        active = resolved
        lock.unlock()
    }

    /// Session for app-level requests that belong to whatever the user is looking at.
    var activeSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        return active ?? .shared
    }

    /// Drops private-mode sessions (and their in-memory cookies) once the last private tab closes.
    func resetPrivateSessions() {
        lock.lock()
        for (key, session) in sessions where key.contains("|p|") {
            session.invalidateAndCancel()
            sessions.removeValue(forKey: key)
            if active === session {
                active = nil
            }
        }
        lock.unlock()
    }
}

/// File-name and path rules shared by every download / file-writing entry point.
enum DownloadPaths {
    static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Reduces untrusted input to a single safe file name: no directories, no `..`,
    /// no control characters, no hidden-file prefix.
    static func sanitizedFilename(_ raw: String?, fallbackURL: URL?) -> String {
        if let name = clean(raw) {
            return name
        }
        if let name = clean(fallbackURL?.lastPathComponent) {
            return name
        }
        return "download-\(Int(Date().timeIntervalSince1970))"
    }

    private static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lastComponent = raw
            .components(separatedBy: CharacterSet(charactersIn: "/\\"))
            .last ?? ""
        var name = String(lastComponent.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != ":"
        })
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        guard !name.isEmpty else { return nil }
        if name.count > 180 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(160))
            name = ext.isEmpty ? stem : "\(stem).\(ext.prefix(16))"
        }
        return name
    }

    /// Picks a path in `directory` that does not overwrite an existing file.
    static func uniqueDestination(for filename: String, in directory: URL = downloadsDirectory) -> URL {
        var dest = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: dest.path) else { return dest }
        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var index = 1
        repeat {
            let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            dest = directory.appendingPathComponent(candidate)
            index += 1
        } while FileManager.default.fileExists(atPath: dest.path) && index < 10_000
        return dest
    }

    /// True when `url` is a file URL that resolves inside one of `roots` (after `..` and symlinks).
    static func isContained(_ url: URL, in roots: [URL]) -> Bool {
        guard url.isFileURL else { return false }
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        return roots.contains { root in
            let base = root.standardizedFileURL.resolvingSymlinksInPath().path
            return target == base || target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
        }
    }
}
