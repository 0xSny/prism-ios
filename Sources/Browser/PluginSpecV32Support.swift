import CryptoKit
import Foundation
import Network
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import Vision
import WebKit

// MARK: - Spec v3.2: Content Scripts & Global CSS

struct PrismPluginContentScriptItem: Sendable {
    var id: String
    var runAt: String
    var world: String
    var allFrames: Bool
    var matches: [String]
    var excludeMatches: [String]
    var code: String
}

struct PrismPluginGlobalCssRuleItem: Codable, Sendable {
    var matches: [String]
    var css: String
}

@MainActor
final class PluginContentScriptEngine {
    static let shared = PluginContentScriptEngine()

    private var configByKey: [String: [String: Any]] = [:]
    private var globalCssByKey: [String: [PrismPluginGlobalCssRuleItem]] = [:]

    private func key(_ profileId: String, _ pluginId: String) -> String {
        "\(profileId)::\(pluginId)"
    }

    func setConfig(profileId: String, pluginId: String, config: [String: Any]) {
        configByKey[key(profileId, pluginId)] = config
    }

    func getConfig(profileId: String, pluginId: String) -> [String: Any] {
        configByKey[key(profileId, pluginId)] ?? [:]
    }

    func setGlobalCss(profileId: String, pluginId: String, rules: [PrismPluginGlobalCssRuleItem]) {
        globalCssByKey[key(profileId, pluginId)] = rules
    }

    func getGlobalCss(profileId: String, pluginId: String) -> [PrismPluginGlobalCssRuleItem] {
        globalCssByKey[key(profileId, pluginId)] ?? []
    }

    func parseContentScripts(from html: String) -> [PrismPluginContentScriptItem] {
        let pattern = #"<script\b([^>]*type=["']application/prism-content-script["'][^>]*)>([\s\S]*?)</script>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = html as NSString
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [PrismPluginContentScriptItem] = []

        for (idx, m) in matches.enumerated() {
            let attrs = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
            let code = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard !code.isEmpty else { continue }

            func attr(_ name: String) -> String {
                let ap = #"\b\#(name)\s*=\s*["']([^"']*)["']"#
                guard let are = try? NSRegularExpression(pattern: ap, options: [.caseInsensitive]) else { return "" }
                let ans = attrs as NSString
                guard let am = are.firstMatch(in: attrs, range: NSRange(location: 0, length: ans.length)),
                      am.range(at: 1).location != NSNotFound else { return "" }
                return ans.substring(with: am.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let matchPatterns = attr("data-matches").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !matchPatterns.isEmpty else { continue }
            let excludePatterns = attr("data-exclude-matches").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let runAtRaw = attr("data-run-at").lowercased()
            let runAt = (runAtRaw == "document-start" || runAtRaw == "document-end") ? runAtRaw : "document-idle"
            let world = attr("data-world").lowercased() == "main" ? "main" : "isolated"
            let allFrames = attr("data-all-frames").lowercased() == "true"
            let id = attr("data-id").isEmpty ? "cs_\(idx + 1)" : attr("data-id")

            out.append(PrismPluginContentScriptItem(
                id: id,
                runAt: runAt,
                world: world,
                allFrames: allFrames,
                matches: matchPatterns,
                excludeMatches: excludePatterns,
                code: code
            ))
        }
        return out
    }

    func buildWKUserScripts(plugins: [SidebarPluginItem], profileId: String, isPrivate: Bool = false) -> [WKUserScript] {
        var scripts: [WKUserScript] = []
        let storageNamespace = PluginPageStorageStore.namespace(profileId: profileId, isPrivate: isPrivate)
        for plugin in plugins where plugin.enabled {
            if plugin.disabledProfileIds?.contains(profileId) == true { continue }
            guard plugin.manifest.permissions.contains("contentScripts") else { continue }

            let cssRules = getGlobalCss(profileId: profileId, pluginId: plugin.id)
            let pluginWorld = PluginPageRuntimeSource.contentScriptWorld(for: plugin.id)
            if !cssRules.isEmpty,
               let cssJsonData = try? JSONSerialization.data(withJSONObject: cssRules.map { ["matches": $0.matches, "css": $0.css] }),
               let cssJson = String(data: cssJsonData, encoding: .utf8) {
                let cssJs = """
                (() => {
                  const rules = \(cssJson);
                  const href = location.href;
                  const toRegex = (p) => {
                    if (p === '*' || p === '<all_urls>' || p === '*://*/*') return /.*/;
                    const esc = p.replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&').replace(/\\*/g, '.*');
                    return new RegExp('^' + esc + '$', 'i');
                  };
                  const matched = rules.filter(r => (r.matches || []).some(p => { try { return toRegex(p).test(href); } catch { return false; } })).map(r => r.css).join('\\n');
                  if (!matched) return;
                  if (typeof CSSStyleSheet !== 'undefined' && 'adoptedStyleSheets' in document) {
                    try {
                      const sheet = new CSSStyleSheet();
                      sheet.replaceSync(matched);
                      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
                      return;
                    } catch {}
                  }
                  const s = document.createElement('style');
                  s.textContent = matched;
                  (document.head || document.documentElement).appendChild(s);
                })();
                """
                scripts.append(WKUserScript(source: cssJs, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: pluginWorld))
            }

            let parsedScripts = parseContentScripts(from: plugin.html)
            guard !parsedScripts.isEmpty else { continue }

            let cfg = getConfig(profileId: profileId, pluginId: plugin.id)
            let cfgJson = (try? JSONSerialization.data(withJSONObject: cfg)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let hasPrismPage = plugin.manifest.permissions.contains("prismPage")
            var storageSnapshotJson = "{}"
            if hasPrismPage {
                let snap = PluginPageStorageStore.shared.snapshot(namespace: storageNamespace, pluginId: plugin.id)
                if let d = try? JSONSerialization.data(withJSONObject: snap),
                   d.count <= PluginPageStorageStore.maxEmbeddedSnapshotBytes,
                   let str = String(data: d, encoding: .utf8) {
                    storageSnapshotJson = str
                }
            }
            let isV36 = Double(plugin.manifest.specVersion ?? "3.5") ?? 3.5 >= 3.6

            for cs in parsedScripts {
                if isV36 && cs.world == "main" {
                    let hasBroad = cs.matches.contains { p in
                        let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t == "*" || t == "<all_urls>" || t == "*://*/*" || t == "https://*/*" || t == "http://*/*" || t == "*://*"
                    }
                    if hasBroad { continue }
                }
                let matchesJson = (try? JSONSerialization.data(withJSONObject: cs.matches)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                let excludesJson = (try? JSONSerialization.data(withJSONObject: cs.excludeMatches)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                let envelope = PluginPageRuntimeSource.buildContentScriptEnvelope(
                    pluginId: plugin.id,
                    scriptId: cs.id,
                    world: cs.world,
                    code: cs.code,
                    configJson: cfgJson,
                    hasPrismPage: hasPrismPage,
                    storageSnapshotJson: storageSnapshotJson
                )
                let wrapper = """
                (() => {
                  \(ProfileFingerprintBypass.jsBypassCheckSnippet)
                  const __matches = \(matchesJson);
                  const __excludes = \(excludesJson);
                  const __href = location.href;
                  const __test = (p) => {
                    if (p === '*' || p === '<all_urls>' || p === '*://*/*') return true;
                    try {
                      const esc = p.replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&').replace(/\\*/g, '.*');
                      return new RegExp('^' + esc + '$', 'i').test(__href);
                    } catch { return false; }
                  };
                  if (!__matches.some(__test) || __excludes.some(__test)) return;
                  \(envelope)
                })();
                """
                let world: WKContentWorld = cs.world == "main" ? .page : pluginWorld
                let time: WKUserScriptInjectionTime = cs.runAt == "document-start" ? .atDocumentStart : .atDocumentEnd
                scripts.append(WKUserScript(source: wrapper, injectionTime: time, forMainFrameOnly: !cs.allFrames, in: world))
            }
        }
        return scripts
    }

    private func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        return String(arr.dropFirst().dropLast())
    }
}

// MARK: - Spec v3.2: Declarative Net Rules -> WKContentRuleList

@MainActor
final class PluginNetRulesEngine {
    static let shared = PluginNetRulesEngine()

    private var rulesByKey: [String: [[String: Any]]] = [:]
    private var compiledByKey: [String: WKContentRuleList] = [:]

    private func key(_ profileId: String, _ pluginId: String) -> String {
        "\(profileId)::\(pluginId)"
    }

    func setRules(profileId: String, pluginId: String, rules: [[String: Any]]) async -> (ok: Bool, warnings: [String]) {
        let k = key(profileId, pluginId)
        rulesByKey[k] = rules
        var wkRules: [[String: Any]] = []
        var warnings: [String] = []

        for rule in rules {
            if let enabled = rule["enabled"] as? Bool, !enabled { continue }
            guard let action = rule["action"] as? [String: Any],
                  let actionType = action["type"] as? String else { continue }
            let cond = (rule["condition"] as? [String: Any]) ?? [:]
            let urlFilter = (cond["urlFilter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var trigger: [String: Any] = [
                "url-filter": urlFilter?.isEmpty == false ? urlFilter! : ".*"
            ]
            if let domains = cond["domains"] as? [String], !domains.isEmpty {
                let filtered = domains.filter { d in
                    let low = d.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "*"))
                    return !ProfileFingerprintBypass.bypassHosts.contains(low) && !low.hasPrefix("accounts.google.")
                }
                if filtered.isEmpty { continue }
                trigger["if-domain"] = filtered
            } else {
                trigger["unless-domain"] = ProfileFingerprintBypass.bypassHosts.sorted().map { "*\($0)" }
            }

            switch actionType {
            case "block":
                wkRules.append([
                    "trigger": trigger,
                    "action": ["type": "block"]
                ])
            case "upgrade-https":
                wkRules.append([
                    "trigger": trigger,
                    "action": ["type": "make-https"]
                ])
            case "modifyHeaders", "redirect":
                warnings.append("WebKit iOS WKContentRuleList does not support \(actionType) rule \(rule["id"] ?? ""); skipped.")
            default:
                break
            }
        }

        guard let store = WKContentRuleListStore.default() else {
            compiledByKey.removeValue(forKey: k)
            return (true, warnings)
        }

        if wkRules.isEmpty {
            compiledByKey.removeValue(forKey: k)
            return (true, warnings)
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: wkRules),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            return (false, warnings)
        }

        let digest = SHA256.hash(data: jsonData).map { String(format: "%02x", $0) }.joined().prefix(12)
        let identifier = "prism-plugin-rules-\(pluginId)-\(digest)"
        if let compiled = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: jsonStr) {
            compiledByKey[k] = compiled
        }
        return (true, warnings)
    }

    func getRules(profileId: String, pluginId: String) -> [[String: Any]] {
        rulesByKey[key(profileId, pluginId)] ?? []
    }

    func clearRules(profileId: String, pluginId: String) {
        let k = key(profileId, pluginId)
        rulesByKey.removeValue(forKey: k)
        compiledByKey.removeValue(forKey: k)
    }

    func apply(to ucc: WKUserContentController, plugins: [SidebarPluginItem], profileId: String) {
        for list in compiledByKey.values {
            ucc.remove(list)
        }
        for plugin in plugins where plugin.enabled {
            if plugin.disabledProfileIds?.contains(profileId) == true { continue }
            guard plugin.manifest.permissions.contains("netRules") else { continue }
            if let list = compiledByKey[key(profileId, plugin.id)] {
                ucc.add(list)
            }
        }
    }
}

// MARK: - Spec v3.2: Bidirectional Event Bridge

@MainActor
final class PluginBridgeRouter {
    static let shared = PluginBridgeRouter()

    private var activeCoordinators: [String: (pluginId: String, profileId: String, dispatch: ([String: Any], @escaping (Result<Any?, Error>) -> Void) -> Void)] = [:]
    private var pendingToTab: [String: (Result<Any?, Error>) -> Void] = [:]

    func registerActivePlugin(
        token: String,
        pluginId: String,
        profileId: String,
        dispatch: @escaping ([String: Any], @escaping (Result<Any?, Error>) -> Void) -> Void
    ) {
        activeCoordinators[token] = (pluginId, profileId, dispatch)
    }

    func unregisterActivePlugin(token: String) {
        activeCoordinators.removeValue(forKey: token)
    }

    func emitFromTab(
        tabId: String,
        profileId: String,
        url: String,
        pluginId: String,
        channel: String,
        payload: Any?,
        syncEngine: SyncEngine?,
        completion: @escaping ([String: Any]) -> Void
    ) {
        guard let plugin = syncEngine?.sidebarPlugins.first(where: { $0.id == pluginId }),
              plugin.enabled,
              plugin.disabledProfileIds?.contains(profileId) != true else {
            completion(["ok": false, "offline": true, "error": "Plugin is unavailable."])
            return
        }
        guard plugin.manifest.permissions.contains("bridge") else {
            completion(["ok": false, "error": "Target plugin does not declare bridge permission."])
            return
        }
        guard let target = activeCoordinators.values.first(where: { $0.pluginId == pluginId && $0.profileId == profileId }) else {
            completion(["ok": false, "offline": true])
            return
        }
        let reqId = "brp_\(UUID().uuidString)"
        let eventPayload: [String: Any] = [
            "kind": "bridge-message",
            "pluginId": pluginId,
            "profileId": profileId,
            "requestId": reqId,
            "tabId": tabId,
            "frameId": 0,
            "url": url,
            "channel": channel,
            "payload": payload ?? NSNull()
        ]
        target.dispatch(eventPayload) { result in
            switch result {
            case .success(let val):
                completion(["ok": true, "data": val ?? NSNull()])
            case .failure(let err):
                completion(["ok": false, "error": err.localizedDescription])
            }
        }
    }

    func sendToTab(
        pluginId: String,
        profileId: String,
        webView: WKWebView?,
        channel: String,
        payload: Any?,
        completion: @escaping (Result<Any?, Error>) -> Void
    ) {
        guard let webView else {
            completion(.failure(NSError(domain: "PrismBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Target tab WebView unavailable."])))
            return
        }
        let reqId = "brt_\(UUID().uuidString)"
        pendingToTab[reqId] = completion
        let obj: [String: Any] = [
            "requestId": reqId,
            "pluginId": pluginId,
            "channel": channel,
            "payload": payload ?? NSNull()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else {
            pendingToTab.removeValue(forKey: reqId)
            completion(.failure(NSError(domain: "PrismBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to serialize payload."])))
            return
        }
        let pidData = (try? JSONSerialization.data(withJSONObject: [pluginId]))
        let pidArr = pidData.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        let pidJson = pidArr.count >= 2 ? String(pidArr.dropFirst().dropLast()) : "\"\""
        let js = "window.__prismCsDispatch && window.__prismCsDispatch[\(pidJson)] && window.__prismCsDispatch[\(pidJson)](\(json));"
        let targetWorld = PluginPageRuntimeSource.contentScriptWorld(for: pluginId)
        webView.evaluateJavaScript(js, in: nil, in: targetWorld) { result in
            if case .failure(let err) = result {
                if let cb = self.pendingToTab.removeValue(forKey: reqId) {
                    cb(.failure(err))
                }
            }
        }
    }

    func resolveFromTab(requestId: String, ok: Bool, data: Any?, error: String?) {
        guard let cb = pendingToTab.removeValue(forKey: requestId) else { return }
        if ok {
            cb(.success(data))
        } else {
            cb(.failure(NSError(domain: "PrismBridge", code: 3, userInfo: [NSLocalizedDescriptionKey: error ?? "Page bridge error"])))
        }
    }

    static func pageBridgeUserScriptSource() -> String {
        // Spec v3.6: Deprecated in .page world; isolated closure bridge is injected via PluginPageRuntimeSource.buildContentScriptEnvelope.
        ""
    }
}

// MARK: - Spec v3.2: Native Notifications

@MainActor
final class PluginNotificationService {
    static let shared = PluginNotificationService()
    private var timestampsByPlugin: [String: [TimeInterval]] = [:]

    func notify(pluginId: String, pluginName: String, title: String, body: String, silent: Bool) async -> [String: Any] {
        let now = Date().timeIntervalSince1970
        var recent = (timestampsByPlugin[pluginId] ?? []).filter { now - $0 < 60 }
        if recent.count >= 5 {
            return ["ok": false, "error": "Notification rate limit exceeded (max 5 per minute per plugin)."]
        }
        recent.append(now)
        timestampsByPlugin[pluginId] = recent

        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else {
            return ["ok": false, "error": "Notification permission denied."]
        }

        let content = UNMutableNotificationContent()
        content.title = "[Prism · \(pluginName)] \(title)"
        content.body = body
        if !silent {
            content.sound = .default
        }
        let req = UNNotificationRequest(identifier: "prism-plugin-\(pluginId)-\(UUID().uuidString)", content: content, trigger: nil)
        do {
            try await center.add(req)
            return ["ok": true]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }
}

// MARK: - Spec v3.2: Managed WebSocket

@MainActor
final class PluginWebSocketManager {
    private var tasks: [String: URLSessionWebSocketTask] = [:]
    private var sessions: [String: URLSession] = [:]

    func open(
        urlString: String,
        protocols: [String]?,
        headers: [String: String]?,
        proxySpec: String?,
        emitEvent: @escaping ([String: Any]) -> Void
    ) throws -> String {
        if tasks.count >= 8 {
            throw NSError(domain: "PrismWS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Maximum 8 concurrent WebSockets per plugin."])
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" else {
            throw NSError(domain: "PrismWS", code: 2, userInfo: [NSLocalizedDescriptionKey: "Only ws:// and wss:// URLs are supported."])
        }

        let cfg = URLSessionConfiguration.ephemeral
        if let proxySpec, !proxySpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, proxySpec.lowercased() != "direct" {
            if let proxyConfig = buildProxyConfig(from: proxySpec) {
                cfg.proxyConfigurations = [proxyConfig]
            }
        }
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        if let headers {
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        if let protocols, !protocols.isEmpty {
            req.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }

        let socketId = "pws_\(UUID().uuidString)"
        let task = session.webSocketTask(with: req)
        tasks[socketId] = task
        sessions[socketId] = session
        task.resume()

        emitEvent(["kind": "ws-event", "socketId": socketId, "event": "open"])
        receiveNext(socketId: socketId, task: task, emitEvent: emitEvent)
        return socketId
    }

    private func receiveNext(socketId: String, task: URLSessionWebSocketTask, emitEvent: @escaping ([String: Any]) -> Void) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        emitEvent(["kind": "ws-event", "socketId": socketId, "event": "message", "isBinary": false, "data": text])
                    case .data(let data):
                        emitEvent(["kind": "ws-event", "socketId": socketId, "event": "message", "isBinary": true, "data": data.base64EncodedString()])
                    @unknown default:
                        break
                    }
                    self.receiveNext(socketId: socketId, task: task, emitEvent: emitEvent)
                case .failure(let err):
                    self.tasks.removeValue(forKey: socketId)
                    self.sessions.removeValue(forKey: socketId)?.invalidateAndCancel()
                    emitEvent(["kind": "ws-event", "socketId": socketId, "event": "error", "error": err.localizedDescription])
                    emitEvent(["kind": "ws-event", "socketId": socketId, "event": "close", "code": 1006, "reason": err.localizedDescription])
                }
            }
        }
    }

    func send(socketId: String, text: String?, base64: String?, isBinary: Bool) async throws {
        guard let task = tasks[socketId] else {
            throw NSError(domain: "PrismWS", code: 3, userInfo: [NSLocalizedDescriptionKey: "WebSocket is not open."])
        }
        if isBinary {
            let data = Data(base64Encoded: base64 ?? "") ?? Data()
            try await task.send(.data(data))
        } else {
            try await task.send(.string(text ?? ""))
        }
    }

    func close(socketId: String, code: Int = 1000, reason: String = "") {
        guard let task = tasks.removeValue(forKey: socketId) else { return }
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.data(using: .utf8))
        sessions.removeValue(forKey: socketId)?.invalidateAndCancel()
    }

    func closeAll() {
        for sid in Array(tasks.keys) {
            close(socketId: sid)
        }
    }

    private func buildProxyConfig(from raw: String) -> ProxyConfiguration? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let socksRange = trimmed.range(of: "socks5://", options: .caseInsensitive) {
            let hostPort = String(trimmed[socksRange.upperBound...]).split(separator: ":")
            if hostPort.count == 2, let port = UInt16(hostPort[1]) {
                return ProxyConfiguration(socksv5Proxy: NWEndpoint.hostPort(host: NWEndpoint.Host(String(hostPort[0])), port: NWEndpoint.Port(integerLiteral: port)))
            }
        }
        let cleaned = trimmed.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: "")
        let hostPort = cleaned.split(separator: ":")
        if hostPort.count == 2, let port = UInt16(hostPort[1]) {
            return ProxyConfiguration(httpCONNECTProxy: NWEndpoint.hostPort(host: NWEndpoint.Host(String(hostPort[0])), port: NWEndpoint.Port(integerLiteral: port)))
        }
        return nil
    }
}

// MARK: - Spec v3.2: Vision Native Offline OCR

enum PluginOcrEngine {
    static func recognize(base64: String?, dataUrl: String?) async -> [String: Any] {
        var rawB64 = (base64 ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rawB64.isEmpty, let dataUrl, let comma = dataUrl.firstIndex(of: ",") {
            rawB64 = String(dataUrl[dataUrl.index(after: comma)...])
        }
        guard let imgData = Data(base64Encoded: rawB64),
              let uiImg = UIImage(data: imgData),
              let cgImg = uiImg.cgImage else {
            return ["ok": false, "fullText": "", "blocks": [], "error": "Invalid image data"]
        }

        return await withCheckedContinuation { cont in
            let request = VNRecognizeTextRequest { req, err in
                if let err {
                    cont.resume(returning: ["ok": false, "fullText": "", "blocks": [], "error": err.localizedDescription])
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                var lines: [String] = []
                var blocks: [[String: Any]] = []
                let imgW = Double(cgImg.width)
                let imgH = Double(cgImg.height)
                for obs in observations {
                    guard let best = obs.topCandidates(1).first else { continue }
                    lines.append(best.string)
                    let box = obs.boundingBox
                    blocks.append([
                        "text": best.string,
                        "confidence": Double(best.confidence),
                        "rect": [
                            "x": box.origin.x * imgW,
                            "y": (1.0 - box.origin.y - box.size.height) * imgH,
                            "width": box.size.width * imgW,
                            "height": box.size.height * imgH
                        ]
                    ])
                }
                cont.resume(returning: [
                    "ok": true,
                    "fullText": lines.joined(separator: "\n"),
                    "blocks": blocks
                ])
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true

            let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    cont.resume(returning: ["ok": false, "fullText": "", "blocks": [], "error": error.localizedDescription])
                }
            }
        }
    }
}

// MARK: - Spec v3.2: Security-Scoped Directory Sandbox (kernel.fs)

struct PluginFsMountRecord: Codable {
    var mountId: String
    var pluginId: String
    var profileId: String
    var name: String
    var alias: String?
    var mode: String
    var bookmarkBase64: String
    var createdAt: Double
}

@MainActor
final class PluginFsMountStore: NSObject, UIDocumentPickerDelegate {
    static let shared = PluginFsMountStore()

    private var mounts: [String: PluginFsMountRecord] = [:]
    private var pendingPick: ((URL?) -> Void)?

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PrismCloud", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("plugin-fs-mounts.json")
    }

    private func loadIfNeeded() {
        guard mounts.isEmpty else { return }
        if let data = try? Data(contentsOf: storeURL),
           let list = try? JSONDecoder().decode([PluginFsMountRecord].self, from: data) {
            for item in list { mounts[item.mountId] = item }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Array(mounts.values)) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    func authorizeDirectory(pluginId: String, profileId: String, alias: String?, mode: String) async -> [String: Any] {
        loadIfNeeded()
        let pickedUrl: URL? = await withCheckedContinuation { cont in
            self.pendingPick = { url in cont.resume(returning: url) }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            picker.delegate = self
            picker.allowsMultipleSelection = false
            Self.topViewController()?.present(picker, animated: true)
        }
        guard let url = pickedUrl else {
            return ["ok": false, "canceled": true]
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return ["ok": false, "error": "Failed to persist security-scoped bookmark."]
        }
        let mountId = "mnt_\(UUID().uuidString.prefix(12))"
        let resolvedMode = mode == "read" ? "read" : "readwrite"
        let rec = PluginFsMountRecord(
            mountId: mountId,
            pluginId: pluginId,
            profileId: profileId,
            name: url.lastPathComponent,
            alias: alias,
            mode: resolvedMode,
            bookmarkBase64: bookmark.base64EncodedString(),
            createdAt: Date().timeIntervalSince1970 * 1000
        )
        mounts[mountId] = rec
        save()
        return ["ok": true, "mountId": mountId, "name": rec.name, "mode": resolvedMode]
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        pendingPick?(urls.first)
        pendingPick = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pendingPick?(nil)
        pendingPick = nil
    }

    func listMounts(pluginId: String, profileId: String) -> [[String: Any]] {
        loadIfNeeded()
        return mounts.values
            .filter { $0.pluginId == pluginId && $0.profileId == profileId }
            .map { ["mountId": $0.mountId, "name": $0.name, "alias": $0.alias ?? NSNull(), "mode": $0.mode, "createdAt": $0.createdAt] }
    }

    func revokeMount(pluginId: String, profileId: String, mountId: String) -> Bool {
        loadIfNeeded()
        guard let rec = mounts[mountId], rec.pluginId == pluginId, rec.profileId == profileId else { return false }
        mounts.removeValue(forKey: mountId)
        save()
        return true
    }

    func withAuthorizedURL<T>(pluginId: String, profileId: String, mountId: String, relPath: String, requireWrite: Bool = false, _ body: (URL, URL) throws -> T) throws -> T {
        loadIfNeeded()
        guard let rec = mounts[mountId], rec.pluginId == pluginId, rec.profileId == profileId else {
            throw NSError(domain: "PrismFS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Mount not found."])
        }
        if requireWrite && rec.mode != "readwrite" {
            throw NSError(domain: "PrismFS", code: 2, userInfo: [NSLocalizedDescriptionKey: "Mount is read-only."])
        }
        guard let bmData = Data(base64Encoded: rec.bookmarkBase64) else {
            throw NSError(domain: "PrismFS", code: 3, userInfo: [NSLocalizedDescriptionKey: "Corrupt bookmark."])
        }
        var stale = false
        let rootUrl = try URL(resolvingBookmarkData: bmData, bookmarkDataIsStale: &stale)
        let accessed = rootUrl.startAccessingSecurityScopedResource()
        defer { if accessed { rootUrl.stopAccessingSecurityScopedResource() } }

        let realRoot = rootUrl.resolvingSymlinksInPath().standardizedFileURL
        let cleanRel = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let candidate = cleanRel.isEmpty ? realRoot : realRoot.appendingPathComponent(cleanRel).resolvingSymlinksInPath().standardizedFileURL
        let rootPath = realRoot.path.hasSuffix("/") ? realRoot.path : realRoot.path + "/"
        if candidate.path != realRoot.path && !candidate.path.hasPrefix(rootPath) {
            throw NSError(domain: "PrismFS", code: 4, userInfo: [NSLocalizedDescriptionKey: "ERR_FS_PATH_TRAVERSAL: path escapes mount root."])
        }
        return try body(realRoot, candidate)
    }

    static func topViewController() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}
