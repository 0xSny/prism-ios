import CryptoKit
import Foundation
import LocalAuthentication
import Network
import Security
import WebKit

// MARK: - Spec v3.5 Service Bus (Same-Profile Isolation)

final class PluginServiceBus {
    static let shared = PluginServiceBus()
    private struct ServiceEntry {
        let profileId: String
        let pluginId: String
        let service: String
        let methods: [String]
    }
    private var services: [String: ServiceEntry] = [:]
    private let lock = NSLock()
    private init() {}

    func registerService(profileId: String, pluginId: String, service: String, methods: [String]) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let pid = profileId.isEmpty ? "default" : profileId
        let entry = ServiceEntry(profileId: pid, pluginId: pluginId, service: service, methods: methods)
        services["\(pid)::\(service)"] = entry
        return ["pluginId": pluginId, "profileId": pid, "service": service, "methods": methods]
    }

    func unregisterPlugin(profileId: String, pluginId: String) {
        lock.lock()
        defer { lock.unlock() }
        services = services.filter { !($0.value.profileId == profileId && $0.value.pluginId == pluginId) }
    }

    func listServices(profileId: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        let pid = profileId.isEmpty ? "default" : profileId
        return services.values.filter { $0.profileId == pid }.map {
            ["pluginId": $0.pluginId, "profileId": $0.profileId, "service": $0.service, "methods": $0.methods]
        }
    }
}

// MARK: - Spec v3.5 Host Services (Translate / Crypto / LLM)

enum PluginHostServices {
    static func cryptoHash(algorithm: String, data: String) -> String {
        let bytes = Data(data.utf8)
        switch algorithm.lowercased() {
        case "sha512":
            return SHA512.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        case "sha1":
            return Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        case "md5":
            return Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        default:
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func cryptoHmac(algorithm: String, key: String, data: String) -> String {
        let symKey = SymmetricKey(data: Data(key.utf8))
        let msg = Data(data.utf8)
        switch algorithm.lowercased() {
        case "sha512":
            return HMAC<SHA512>.authenticationCode(for: msg, using: symKey).map { String(format: "%02x", $0) }.joined()
        default:
            return HMAC<SHA256>.authenticationCode(for: msg, using: symKey).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func cryptoRandomBytes(length: Int) -> String {
        let count = max(1, min(4096, length))
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    static func translate(_ texts: [String], targetLang: String) async -> (texts: [String], ok: Bool) {
        return await TranslatorService.translateBatch(texts, targetLang: targetLang)
    }

    static func llmChat(baseUrl: String, apiKey: String, model: String, messages: [[String: Any]]) async -> [String: Any] {
        let cleanBase = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBase.isEmpty, !cleanKey.isEmpty else {
            return ["ok": false, "error": "Global LLM endpoint/API key is not configured"]
        }
        let endpoint = cleanBase.hasSuffix("/chat/completions") ? cleanBase : "\(cleanBase)/chat/completions"
        guard let url = URL(string: endpoint) else {
            return ["ok": false, "error": "Invalid LLM endpoint URL"]
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        let bodyObj: [String: Any] = ["model": model.isEmpty ? "gpt-4o-mini" : model, "messages": messages]
        req.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)
        do {
            let (data, resp) = try await ProfileNetworkSessions.shared.activeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                return ["ok": false, "error": "LLM HTTP \(code)"]
            }
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let first = choices.first,
               let msg = first["message"] as? [String: Any],
               let content = msg["content"] as? String {
                return ["ok": true, "content": content, "model": model]
            }
            return ["ok": false, "error": "Malformed LLM response"]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }
}

// MARK: - Spec v3.5 Hardware Vault (Keychain + FaceID/TouchID)

final class PluginHardwareVault {
    static let shared = PluginHardwareVault()
    private init() {}

    private func serviceName(profileId: String, pluginId: String) -> String {
        "com.zzaoo.prism.pluginvault.\(profileId).\(pluginId)"
    }

    func setSecret(profileId: String, pluginId: String, key: String, value: String, requireBiometric: Bool) -> Bool {
        let svc = serviceName(profileId: profileId, pluginId: pluginId)
        let payload: [String: Any] = ["v": value, "bio": requireBiometric, "ts": Date().timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    func getSecret(profileId: String, pluginId: String, key: String, reason: String?) async -> (found: Bool, value: String?, error: String?) {
        let svc = serviceName(profileId: profileId, pluginId: pluginId)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let val = obj["v"] as? String else {
            return (false, nil, nil)
        }
        if (obj["bio"] as? Bool) == true {
            let ctx = LAContext()
            var authError: NSError?
            guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
                return (true, nil, authError?.localizedDescription ?? "Biometric unavailable")
            }
            let ok = await withCheckedContinuation { cont in
                ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason ?? "Prism Vault Access") { success, _ in
                    cont.resume(returning: success)
                }
            }
            if !ok {
                return (true, nil, "Biometric verification cancelled or failed")
            }
        }
        return (true, val, nil)
    }

    func deleteSecret(profileId: String, pluginId: String, key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(profileId: profileId, pluginId: pluginId),
            kSecAttrAccount as String: key,
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }
}

// MARK: - Spec v3.5 Virtual Protocol Handler (prism-ext:// + Range 206 + No-Script CSP)

final class PluginVirtualProtocolHandler: NSObject, WKURLSchemeHandler {
    static let shared = PluginVirtualProtocolHandler()
    private struct RouteEntry {
        let pluginId: String
        let prefix: String
        let files: [String: (data: Data, mime: String)]
    }
    private var routes: [String: RouteEntry] = [:]
    private let lock = NSLock()

    func register(pluginId: String, prefix: String, files: [String: [String: Any]]) -> String {
        lock.lock()
        defer { lock.unlock() }
        let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let pfx = cleanPrefix.isEmpty ? "assets" : cleanPrefix
        var parsed: [String: (Data, String)] = [:]
        for (k, v) in files {
            let rel = k.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if rel.contains("..") { continue }
            let mime = (v["mime"] as? String) ?? "application/octet-stream"
            if let b64 = v["base64"] as? String, let d = Data(base64Encoded: b64) {
                parsed[rel] = (d, mime)
            } else if let txt = v["text"] as? String, let d = txt.data(using: .utf8) {
                parsed[rel] = (d, mime)
            }
        }
        routes["\(pluginId)::\(pfx)"] = RouteEntry(pluginId: pluginId, prefix: pfx, files: parsed)
        return "prism-ext://\(pluginId)/\(pfx)/"
    }

    func unregister(pluginId: String, prefix: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let prefix {
            routes.removeValue(forKey: "\(pluginId)::\(prefix.lowercased())")
        } else {
            routes = routes.filter { $0.value.pluginId != pluginId }
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let host = url.host?.lowercased() else {
            urlSchemeTask.didFailWithError(NSError(domain: "PrismExt", code: 400))
            return
        }
        let comps = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).split(separator: "/", maxSplits: 1)
        let prefix = comps.first.map { String($0).lowercased() } ?? "assets"
        let rel = comps.count > 1 ? String(comps[1]) : ""
        lock.lock()
        let entry = routes["\(host)::\(prefix)"]
        lock.unlock()
        guard let asset = entry?.files[rel] else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }
        let total = asset.data.count
        let csp = "default-src 'none'; script-src 'none'; img-src * data: blob:; media-src * data: blob:; style-src 'unsafe-inline';"
        if let rangeVal = urlSchemeTask.request.value(forHTTPHeaderField: "Range"),
           rangeVal.lowercased().hasPrefix("bytes=") {
            let parts = rangeVal.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = parts.first.flatMap { Int($0) } ?? 0
            let end = min(total - 1, (parts.count > 1 ? Int(parts[1]) : nil) ?? (total - 1))
            if start <= end && start < total {
                let slice = asset.data.subdata(in: start..<(end + 1))
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": asset.mime,
                    "Accept-Ranges": "bytes",
                    "Content-Range": "bytes \(start)-\(end)/\(total)",
                    "Content-Length": "\(slice.count)",
                    "Content-Security-Policy": csp,
                ])!
                urlSchemeTask.didReceive(resp)
                urlSchemeTask.didReceive(slice)
                urlSchemeTask.didFinish()
                return
            }
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": asset.mime,
            "Accept-Ranges": "bytes",
            "Content-Length": "\(total)",
            "Content-Security-Policy": csp,
        ])!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(asset.data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

// MARK: - Spec v3.5 Ed25519 Signature Verification

enum PluginEd25519Updater {
    static func extractSignature(html: String, headerSignature: String? = nil) -> (signature: String?, signedPayload: String) {
        let stripped = html.hasPrefix("\u{FEFF}") ? String(html.dropFirst()) : html
        if let hdr = headerSignature?.trimmingCharacters(in: .whitespacesAndNewlines), !hdr.isEmpty {
            return (hdr, stripped)
        }
        let pattern = #"^\s*<!--\s*prism-signature:\s*([A-Za-z0-9+/=_-]+)\s*-->\r?\n?"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)),
           let sigRange = Range(match.range(at: 1), in: stripped),
           let fullRange = Range(match.range(at: 0), in: stripped) {
            let sig = String(stripped[sigRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let payload = String(stripped[fullRange.upperBound...])
            return (sig, payload)
        }
        return (nil, stripped)
    }

    static func verify(html: String, signatureBase64: String, publicKeyBase64: String, version: String? = nil) -> Bool {
        guard let sigData = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              sigData.count == 64,
              let keyData = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        if pubKey.isValidSignature(sigData, for: Data(html.utf8)) {
            return true
        }
        if let version {
            return pubKey.isValidSignature(sigData, for: Data("\(version)\n\(html)".utf8))
        }
        return false
    }

    static func verifyUpdate(html: String, headerSignature: String?, publicKeyBase64: String, version: String? = nil) -> Bool {
        let extracted = extractSignature(html: html, headerSignature: headerSignature)
        guard let sig = extracted.signature, !sig.isEmpty else { return false }
        return verify(html: extracted.signedPayload, signatureBase64: sig, publicKeyBase64: publicKeyBase64, version: version)
    }
}

// MARK: - Spec v3.5 App Group Share Queue

struct SharedPluginItem: Codable, Sendable {
    var kind: String
    var text: String?
    var url: String?
    var name: String?
    var mime: String?
    var base64: String?
}

enum PluginShareQueueStore {
    static let appGroupId = "group.com.prism.browser"
    static let queueKey = "prism_plugin_share_queue_v1"

    static func enqueue(_ items: [SharedPluginItem]) {
        guard let defaults = UserDefaults(suiteName: appGroupId),
              let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: queueKey)
    }

    static func drain() -> [SharedPluginItem] {
        guard let defaults = UserDefaults(suiteName: appGroupId),
              let data = defaults.data(forKey: queueKey),
              let items = try? JSONDecoder().decode([SharedPluginItem].self, from: data) else {
            return []
        }
        defaults.removeObject(forKey: queueKey)
        return items
    }
}
