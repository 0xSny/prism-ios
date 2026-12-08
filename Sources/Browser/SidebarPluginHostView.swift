import Foundation
import Network
import SwiftUI
import UIKit
import WebKit

enum SidebarPluginMetaParser {
    private static let validPermissions: Set<String> = [
        "net",
        "clipboard.read",
        "clipboard.write",
        "storage",
        "toast",
        "tabs.read",
        "tabs.open",
        "tabs.manage",
        "bookmarks",
        "history",
        "alarms",
        "bridge",
        "page.read",
        "page.write",
        "prismPage",
        "files.save",
        "downloads",
        "contextMenu",
        "contentScripts",
        "netRules",
        "bus",
        "host",
        "omnibox",
        "kernel.sniff",
        "kernel.input",
        "kernel.dom",
        "kernel.session",
        "kernel.native",
        "kernel.peer",
        "kernel.intercept",
        "kernel.media",
        "kernel.fs",
        "kernel.automation",
        "kernel.system",
        "kernel.profiles",
        "kernel.vault",
        "kernel.protocol",
        "kernel.socket",
    ]

    private static let validContextMenus: Set<String> = [
        "selection",
        "image",
        "link",
        "page",
    ]

    static func slugify(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevDash = false
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_") {
                out.append(ch)
                prevDash = false
            } else if ch == "-" {
                if !out.isEmpty && !prevDash {
                    out.append("-")
                    prevDash = true
                }
            } else if !out.isEmpty && !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty {
            let hash = UInt32(truncatingIfNeeded: raw.hashValue)
            return "plugin-\(String(hash, radix: 36))"
        }
        return String(out.prefix(64))
    }

    static func parseHTML(_ rawHtml: String, fallbackName: String? = nil) throws -> (manifest: SidebarPluginManifest, html: String) {
        let html = rawHtml.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !html.isEmpty else {
            throw NSError(domain: "PrismPlugin", code: 1, userInfo: [NSLocalizedDescriptionKey: "Plugin HTML cannot be empty"])
        }

        let pattern = #"<script\b[^>]*type=["']application/prism-manifest\+json["'][^>]*>([\s\S]*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: rawHtml, range: NSRange(rawHtml.startIndex..., in: rawHtml)),
              let jsonRange = Range(match.range(at: 1), in: rawHtml) else {
            throw NSError(
                domain: "PrismPlugin",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Missing <script type=\"application/prism-manifest+json\">"]
            )
        }

        let jsonStr = String(rawHtml[jsonRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonData = jsonStr.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw NSError(domain: "PrismPlugin", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid manifest JSON"])
        }

        let rawName = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? (fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : rawName
        guard !name.isEmpty else {
            throw NSError(domain: "PrismPlugin", code: 4, userInfo: [NSLocalizedDescriptionKey: "Manifest missing required \"name\""])
        }

        let rawId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = rawId.isEmpty ? slugify(name) : slugify(rawId)
        let rawVer = (obj["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let version = rawVer.isEmpty ? "1.0.0" : rawVer
        let rawSpecVer = (obj["specVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let specVersion = (rawSpecVer?.isEmpty == false) ? rawSpecVer : nil
        try PrismPluginStaticLinter.assertPasses(rawHtml, specVersion: specVersion)
        let description = (obj["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let author = (obj["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let icon = (obj["icon"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawPerms = (obj["permissions"] as? [Any])?.compactMap { $0 as? String } ?? []
        var perms: [String] = []
        for p in rawPerms where validPermissions.contains(p) && !perms.contains(p) {
            perms.append(p)
        }

        let rawPlatforms = (obj["platforms"] as? [Any])?.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var platforms: [String]? = nil
        if let rawPlatforms, !rawPlatforms.isEmpty {
            var pSet: [String] = []
            for p in rawPlatforms {
                if p == "desktop" || p == "pc" {
                    if !pSet.contains("desktop") { pSet.append("desktop") }
                } else if p == "ios" || p == "mobile" {
                    if !pSet.contains("ios") { pSet.append("ios") }
                }
            }
            if !pSet.isEmpty { platforms = pSet }
        }

        let hostPermissions = (obj["hostPermissions"] as? [Any])?
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let rawCtx = (obj["contextMenus"] as? [Any])?
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { validContextMenus.contains($0) }

        let urlMatches = (obj["urlMatches"] as? [Any])?
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let rawShortcut = (obj["shortcut"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKernelReason = (obj["kernelReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validSurfaces: Set<String> = ["sidebar", "tab", "split", "popover", "newtab", "headless"]
        let surfaces = (obj["surfaces"] as? [Any])?
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { validSurfaces.contains($0) }
        let rawDefaultSurface = (obj["defaultSurface"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let defaultSurface = (rawDefaultSurface != nil && validSurfaces.contains(rawDefaultSurface!)) ? rawDefaultSurface! : "popover"
        let updateUrl = (obj["updateUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let publicKey = (obj["publicKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let manifest = SidebarPluginManifest(
            id: id,
            name: name,
            version: version,
            specVersion: specVersion,
            description: description,
            author: (author?.isEmpty == false) ? author : nil,
            icon: (icon?.isEmpty == false) ? String(icon!.prefix(16)) : nil,
            permissions: perms,
            kernelReason: (rawKernelReason?.isEmpty == false) ? String(rawKernelReason!.prefix(300)) : nil,
            platforms: platforms,
            hostPermissions: (hostPermissions?.isEmpty == false) ? hostPermissions : nil,
            contextMenus: (rawCtx?.isEmpty == false) ? Array(Set(rawCtx!)) : nil,
            urlMatches: (urlMatches?.isEmpty == false) ? urlMatches : nil,
            shortcut: (rawShortcut?.isEmpty == false) ? String(rawShortcut!.prefix(40)) : nil,
            surfaces: (surfaces?.isEmpty == false) ? Array(Set(surfaces!)) : nil,
            defaultSurface: defaultSurface,
            updateUrl: (updateUrl?.isEmpty == false) ? updateUrl : nil,
            publicKey: (publicKey?.isEmpty == false) ? publicKey : nil
        )
        return (manifest, rawHtml)
    }

    static func matchesIOS(_ manifest: SidebarPluginManifest) -> Bool {
        guard let platforms = manifest.platforms, !platforms.isEmpty else { return true }
        return platforms.contains("ios")
    }
}

final class SidebarPluginStorageStore {
    static let shared = SidebarPluginStorageStore()
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.zzaoo.prism.plugin.storage")
    private var data: [String: [String: AnyCodableValue]] = [:]

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("PrismCloud", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("sidebar-plugin-storage.json")
        if let raw = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: raw) {
            data = decoded
        }
    }

    private func bucketKey(profileId: String, pluginId: String) -> String {
        "\(profileId)::\(pluginId)"
    }

    func getAll(profileId: String, pluginId: String) -> [String: Any] {
        queue.sync {
            let bucket = data[bucketKey(profileId: profileId, pluginId: pluginId)] ?? [:]
            var out: [String: Any] = [:]
            for (k, v) in bucket { out[k] = v.rawValue }
            return out
        }
    }

    func setValue(profileId: String, pluginId: String, key: String, value: Any?) {
        queue.async {
            let bk = self.bucketKey(profileId: profileId, pluginId: pluginId)
            var bucket = self.data[bk] ?? [:]
            if let wrapped = AnyCodableValue.from(value), !(value is NSNull) {
                bucket[key] = wrapped
            } else {
                bucket.removeValue(forKey: key)
            }
            self.data[bk] = bucket
            self.persistLocked()
        }
    }

    func removeValue(profileId: String, pluginId: String, key: String) {
        queue.async {
            let bk = self.bucketKey(profileId: profileId, pluginId: pluginId)
            self.data[bk]?.removeValue(forKey: key)
            self.persistLocked()
        }
    }

    func clear(profileId: String, pluginId: String) {
        queue.async {
            self.data.removeValue(forKey: self.bucketKey(profileId: profileId, pluginId: pluginId))
            self.persistLocked()
        }
    }

    func clearPlugin(_ pluginId: String) {
        queue.async {
            let suffix = "::\(pluginId)"
            self.data = self.data.filter { !$0.key.hasSuffix(suffix) }
            self.persistLocked()
        }
    }

    private func persistLocked() {
        if let encoded = try? JSONEncoder().encode(data) {
            try? encoded.write(to: fileURL, options: .atomic)
        }
    }
}

struct SidebarPluginRunnerSheet: View {
    let plugin: SidebarPluginItem
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var toastText: String?
    @State private var pendingKernelReply: ((Bool) -> Void)?

    private var activeProfile: BrowserProfile {
        syncEngine.profiles.first(where: { $0.id == tabManager.activeTab?.profileId }) ?? .defaultProfile
    }

    private var currentPlugin: SidebarPluginItem {
        syncEngine.sidebarPlugins.first(where: { $0.id == plugin.id }) ?? plugin
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                SidebarPluginWebView(
                    plugin: currentPlugin,
                    profile: activeProfile,
                    isDark: colorScheme == .dark,
                    syncEngine: syncEngine,
                    tabManager: tabManager,
                    onToast: { msg in
                        toastText = msg
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                            if toastText == msg { toastText = nil }
                        }
                    },
                    onKernelRequest: { completion in
                        pendingKernelReply = completion
                    }
                )
                .ignoresSafeArea(.container, edges: .bottom)

                if let toastText {
                    Text(toastText)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 6)
                        .padding(.top, 10)
                        .transition(.opacity)
                }
            }
            .navigationTitle(plugin.manifest.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.t("关闭", "Close")) { dismiss() }
                }
            }
            .onDisappear {
                PluginSqliteStore.shared.closeHandles(for: plugin.id)
                let prefixData = (try? JSONSerialization.data(withJSONObject: ["prism-plugin-css-\(plugin.id)-"])) ?? Data("[\"\"]".utf8)
                let prefixArr = String(data: prefixData, encoding: .utf8) ?? "[\"\"]"
                let cleanupJs = "(() => { const p = (\(prefixArr))[0]; document.querySelectorAll('style[id]').forEach(s => { if (s.id.startsWith(p)) s.remove(); }); })()"
                tabManager.activeTab?.webView?.evaluateJavaScript(cleanupJs, completionHandler: nil)
            }
            .alert(
                L10n.t("授予内核特权 (Spec v3.0)", "Grant Kernel Privileges (Spec v3.0)"),
                isPresented: Binding(
                    get: { pendingKernelReply != nil },
                    set: { if !$0 { pendingKernelReply?(false); pendingKernelReply = nil } }
                )
            ) {
                Button(L10n.t("拒绝", "Deny"), role: .cancel) {
                    pendingKernelReply?(false)
                    pendingKernelReply = nil
                }
                Button(L10n.t("永久授予内核特权", "Grant Kernel Access")) {
                    syncEngine.setSidebarPluginKernelGrant(id: plugin.id, granted: true)
                    pendingKernelReply?(true)
                    pendingKernelReply = nil
                }
            } message: {
                let perms = currentPlugin.manifest.permissions.filter { $0.hasPrefix("kernel.") }.joined(separator: ", ")
                let reason = currentPlugin.manifest.kernelReason ?? ""
                Text(reason.isEmpty ? perms : "\(perms)\n\n\(reason)")
            }
        }
    }
}

private struct SidebarPluginWebView: UIViewRepresentable {
    let plugin: SidebarPluginItem
    let profile: BrowserProfile
    let isDark: Bool
    let syncEngine: SyncEngine
    let tabManager: TabManager
    let onToast: (String) -> Void
    let onKernelRequest: (@escaping (Bool) -> Void) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(plugin: plugin, profile: profile, syncEngine: syncEngine, tabManager: tabManager, onToast: onToast, onKernelRequest: onKernelRequest)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.userContentController.add(context.coordinator, name: "prismPluginBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        context.coordinator.webView = wv
        context.coordinator.registerLifecycleObservers()
        let html = buildInjectedHtml()
        wv.loadHTMLString(html, baseURL: nil)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.plugin = plugin
        context.coordinator.profile = profile
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.teardown()
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "prismPluginBridge")
        uiView.stopLoading()
        coordinator.webView = nil
    }

    private func buildInjectedHtml() -> String {
        let kernelGranted = plugin.kernelGranted == true
        let metaObj: [String: Any] = [
            "id": plugin.manifest.id,
            "name": plugin.manifest.name,
            "version": plugin.manifest.version,
            "description": plugin.manifest.description,
            "icon": plugin.manifest.icon ?? "",
            "permissions": plugin.manifest.permissions,
            "kernelReason": plugin.manifest.kernelReason ?? "",
            "kernelGranted": kernelGranted,
        ]
        let ctxObj: [String: Any] = [
            "platform": "ios",
            "isMobile": true,
            "isDesktop": false,
            "profileId": profile.id,
            "profileName": profile.name,
            "theme": isDark ? "dark" : "light",
            "language": "zh-CN",
            "surface": "popover",
            "isBackground": false,
            "targetTabId": tabManager.activeTab?.id.uuidString ?? "",
        ]
        let capObj: [String: Any] = [
            "specVersion": "3.6",
            "kernelGranted": kernelGranted,
            "sniffMode": "hook-lite",
            "trustedInput": "responder-lite",
            "deepDomPierce": false,
            "perRequestProxy": true,
            "nativeMuxer": true,
            "nativeSqlite": true,
            "peerRelay": true,
            "fullTabSurface": false,
            "declarativeContentScripts": true,
            "declarativeNetRules": true,
            "eventBridge": true,
            "tabManagement": true,
            "backgroundAlarms": false,
            "managedWebSocket": true,
            "responseIntercept": false,
            "tabAudioCapture": false,
            "authorizedFs": true,
            "headlessAutomation": false,
            "nativeOcr": true,
            "boundCliTools": false,
            "splitSurface": true,
            "popoverSurface": true,
            "newtabSurface": true,
            "serviceBus": true,
            "hostCapabilities": true,
            "omniboxProvider": true,
            "globalCommands": true,
            "fileHandlers": true,
            "mcpToolMount": true,
            "profileOrchestration": false,
            "hardwareVault": true,
            "virtualProtocol": true,
            "networkSocket": true,
            "ed25519Updates": true,
            "wasmSandbox": true,
            "prismPage": true,
            "closedShadowUi": true,
            "stealthClosureBridge": true,
        ]
        let metaData = (try? JSONSerialization.data(withJSONObject: metaObj)) ?? Data("{}".utf8)
        let ctxData = (try? JSONSerialization.data(withJSONObject: ctxObj)) ?? Data("{}".utf8)
        let capData = (try? JSONSerialization.data(withJSONObject: capObj)) ?? Data("{}".utf8)
        let metaJSON = String(data: metaData, encoding: .utf8) ?? "{}"
        let ctxJSON = String(data: ctxData, encoding: .utf8) ?? "{}"
        let capJSON = String(data: capData, encoding: .utf8) ?? "{}"
        let bg = isDark ? "#1e2024" : "#ffffff"
        let surf = isDark ? "#282a2e" : "#f8fafc"
        let surf2 = isDark ? "#32353b" : "#f1f5f9"
        let border = isDark ? "rgba(255,255,255,0.12)" : "#e2e8f0"
        let text = isDark ? "#f1f5f9" : "#0f172a"
        let muted = isDark ? "#94a3b8" : "#64748b"

        let prismUiScript = Self.prismUiEngineScript
        let bootstrap = """
        <meta http-equiv="Content-Security-Policy" content="default-src 'self' 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval' data: blob: prism-ext:; img-src https: http: * data: blob: prism-ext:; media-src https: http: * data: blob: prism-ext:; connect-src * data: blob: ws: wss: prism-ext:;" />
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
        <style id="prism-plugin-theme-vars">
        \(Self.prismUiLiquidGlassCss)
        </style>
        <script>
        document.documentElement.setAttribute('data-prism-theme', '\(isDark ? "dark" : "light")');
        document.documentElement.setAttribute('data-prism-surface', 'popover');
        (function(){
          'use strict';
          const __META = Object.freeze(\(metaJSON));
          const __CTX = Object.freeze(\(ctxJSON));
          let __kernelGranted = Boolean(__META.kernelGranted);
          const __pending = new Map();
          const __tabActivatedListeners = new Set();
          const __tabUpdatedListeners = new Set();
          const __bridgeListeners = new Set();
          const __wsSockets = new Map();
          const __peerTaskListeners = new Set();
          const __streamProgressListeners = new Map();
          const __muxProgressListeners = new Map();
          let __seq = 0;
          window.__prismPluginKernelEvent = function(ev) {
            if (!ev) return;
            if (ev.kind === 'bridge-message') {
              const reqId = typeof ev.requestId === 'string' ? ev.requestId : '';
              const payload = { tabId: ev.tabId, frameId: ev.frameId || 0, url: ev.url || '', channel: ev.channel || '', payload: ev.payload };
              let firstPromise = null;
              for (const cb of __bridgeListeners) {
                try {
                  const r = cb(payload);
                  if (firstPromise === null) firstPromise = Promise.resolve(r);
                } catch (err) {
                  if (firstPromise === null) firstPromise = Promise.reject(err);
                }
              }
              if (reqId) {
                Promise.resolve(firstPromise).then(
                  (data) => callHost('bridge.reply', { requestId: reqId, ok: true, data }).catch(() => {}),
                  (err) => callHost('bridge.reply', { requestId: reqId, ok: false, error: err && err.message ? err.message : String(err) }).catch(() => {})
                );
              }
            } else if (ev.kind === 'ws-event' && ev.socketId) {
              const sock = __wsSockets.get(ev.socketId);
              if (sock) sock._dispatch(ev);
            } else if (ev.kind === 'peer-task' && ev.task) {
              for (const cb of __peerTaskListeners) { try { cb(ev.task); } catch {} }
            } else if (ev.kind === 'stream-progress' && ev.taskId) {
              const cb = __streamProgressListeners.get(ev.taskId);
              if (cb) { try { cb({ percent: Number(ev.percent ?? 0), transferredBytes: Number(ev.transferredBytes ?? ev.receivedBytes ?? 0), receivedBytes: Number(ev.receivedBytes ?? ev.transferredBytes ?? 0), totalBytes: ev.totalBytes, speedBps: ev.speedBps }); } catch {} }
            } else if (ev.kind === 'mux-progress' && ev.taskId) {
              const cb = __muxProgressListeners.get(ev.taskId);
              if (cb) { try { cb({ percent: Number(ev.percent ?? 0), transferredBytes: Number(ev.transferredBytes ?? 0), totalBytes: ev.totalBytes, speedBps: ev.speedBps }); } catch {} }
            }
          };
          window.__prismPluginTabEvent = function(ev) {
            if (!ev) return;
            if (ev.kind === 'activated' && ev.tab) {
              for (const cb of __tabActivatedListeners) { try { cb(ev.tab); } catch {} }
            } else if (ev.kind === 'updated' && ev.event) {
              for (const cb of __tabUpdatedListeners) { try { cb(ev.event); } catch {} }
            }
          };
          window.__prismPluginReply = function(id, res) {
            const e = __pending.get(id);
            if (!e) return;
            __pending.delete(id);
            if (!res || !res.ok) {
              const err = new Error((res && res.error) || 'Plugin RPC failed');
              if (res && res.code) err.code = res.code;
              e.reject(err);
            } else e.resolve(res.data);
          };
          function callHost(method, params) {
            return new Promise((resolve, reject) => {
              const id = 'ios_' + (++__seq) + '_' + Date.now();
              __pending.set(id, { resolve, reject });
              window.webkit.messageHandlers.prismPluginBridge.postMessage({ id, method, params: params || {} });
            });
          }
          function uint8ToB64(bytes) {
            const C = 0x8000, parts = [];
            for (let i = 0; i < bytes.length; i += C) parts.push(String.fromCharCode.apply(null, bytes.subarray(i, i + C)));
            return btoa(parts.join(''));
          }
          function b64ToUint8(b64) {
            const bin = atob(b64), out = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
            return out;
          }
          async function serializeBody(body, headers) {
            if (body === undefined || body === null) return {};
            if (typeof FormData !== 'undefined' && body instanceof FormData) {
              const multipart = [];
              for (const entry of body.entries()) {
                const name = String(entry[0]), val = entry[1];
                if (typeof Blob !== 'undefined' && val instanceof Blob) {
                  const ab = await val.arrayBuffer();
                  multipart.push({ name, filename: val.name || 'blob', contentType: val.type || 'application/octet-stream', base64: uint8ToB64(new Uint8Array(ab)) });
                } else {
                  multipart.push({ name, value: String(val) });
                }
              }
              return { multipart };
            }
            if (typeof Blob !== 'undefined' && body instanceof Blob) {
              const ab = await body.arrayBuffer();
              return { bodyBase64: uint8ToB64(new Uint8Array(ab)), bodyContentType: body.type || undefined };
            }
            if (body instanceof ArrayBuffer) return { bodyBase64: uint8ToB64(new Uint8Array(body)) };
            if (ArrayBuffer.isView(body)) return { bodyBase64: uint8ToB64(new Uint8Array(body.buffer, body.byteOffset, body.byteLength)) };
            return { data: String(body) };
          }
          async function netRequest(optsOrUrl, maybeOpts) {
            const opts = typeof optsOrUrl === 'string' ? Object.assign({}, maybeOpts || {}, { url: optsOrUrl }) : Object.assign({}, optsOrUrl || {});
            const headers = Object.assign({}, opts.headers || {});
            let bodyPayload = {};
            if (opts.json !== undefined) {
              headers['Content-Type'] = headers['Content-Type'] || 'application/json';
              bodyPayload = { data: JSON.stringify(opts.json) };
            } else if (opts.body !== undefined || opts.data !== undefined) {
              const raw = opts.body !== undefined ? opts.body : opts.data;
              bodyPayload = await serializeBody(raw, headers);
            }
            const res = await callHost('net.request', Object.assign({ method: opts.method || 'GET', url: String(opts.url), requestId: opts.requestId ? String(opts.requestId) : undefined, headers, unsafeHeaders: opts.unsafeHeaders || undefined, proxy: opts.proxy || undefined, timeout: opts.timeout || 30000, responseType: opts.responseType }, bodyPayload));
            const rt = String(opts.responseType || '').toLowerCase();
            let parsedData = res.responseText;
            if (rt === 'arraybuffer' && res.base64Body) parsedData = b64ToUint8(res.base64Body).buffer;
            else if (rt === 'blob' && res.base64Body) parsedData = new Blob([b64ToUint8(res.base64Body)]);
            else if (rt === 'json') {
              try { parsedData = JSON.parse(res.responseText); } catch { parsedData = null; }
            } else if (!rt && res.headers && String(res.headers['content-type'] || '').includes('application/json')) {
              try { parsedData = JSON.parse(res.responseText); } catch {}
            }
            return { ok: res.status >= 200 && res.status < 300, status: res.status, statusText: res.statusText || '', finalUrl: res.finalUrl || String(opts.url), headers: res.headers || {}, responseHeaders: res.responseHeaders || '', responseText: res.responseText || '', data: parsedData };
          }
          const __CAP = \(capJSON);
          window.prismPlugin = Object.freeze({
            meta: __META,
            get context() { return __CTX; },
            get capabilities() { return Object.assign({}, __CAP, { kernelGranted: __kernelGranted }); },
            onContextChange: () => () => {},
            onAction: () => () => {},
            getLastAction: () => null,
            permissions: Object.freeze({
              getStatus: () => callHost('permissions.getStatus', {}),
              requestKernelAccess: async (reason) => {
                const res = await callHost('permissions.requestKernelAccess', { reason: reason || '' });
                if (res && res.granted) {
                  __kernelGranted = true;
                  try { window.dispatchEvent(new CustomEvent('prism:kernel-status', { detail: { kernelGranted: true, kernelUnlocked: true } })); } catch {}
                }
                return res;
              },
            }),
            net: Object.freeze({
              request: netRequest,
              abort: (requestId) => callHost('net.abort', { requestId: String(requestId || '') }),
              openWebSocket: async (opts) => {
                const o = opts && typeof opts === 'object' ? opts : {};
                const openRes = await callHost('net.ws.open', {
                  url: String(o.url || ''),
                  protocols: Array.isArray(o.protocols) ? o.protocols : undefined,
                  headers: o.headers && typeof o.headers === 'object' ? o.headers : undefined,
                  proxy: o.proxy,
                });
                const socketId = openRes && openRes.socketId ? String(openRes.socketId) : '';
                const openCbs = new Set(), msgCbs = new Set(), closeCbs = new Set(), errCbs = new Set();
                const sock = Object.freeze({
                  socketId,
                  send: (data) => callHost('net.ws.send', { socketId, data: String(data ?? ''), isBinary: false }),
                  close: (code, reason) => callHost('net.ws.close', { socketId, code, reason }),
                  onOpen: (cb) => { if (typeof cb === 'function') openCbs.add(cb); return () => openCbs.delete(cb); },
                  onMessage: (cb) => { if (typeof cb === 'function') msgCbs.add(cb); return () => msgCbs.delete(cb); },
                  onClose: (cb) => { if (typeof cb === 'function') closeCbs.add(cb); return () => closeCbs.delete(cb); },
                  onError: (cb) => { if (typeof cb === 'function') errCbs.add(cb); return () => errCbs.delete(cb); },
                });
                __wsSockets.set(socketId, {
                  _dispatch: (ev) => {
                    if (ev.event === 'open') { for (const cb of openCbs) try { cb(); } catch {} }
                    else if (ev.event === 'message') { for (const cb of msgCbs) try { cb({ data: ev.data, isBinary: Boolean(ev.isBinary) }); } catch {} }
                    else if (ev.event === 'close') { __wsSockets.delete(socketId); for (const cb of closeCbs) try { cb({ code: ev.code || 1000, reason: ev.reason || '' }); } catch {} }
                    else if (ev.event === 'error') { for (const cb of errCbs) try { cb(new Error(ev.error || 'WebSocket error')); } catch {} }
                  }
                });
                return sock;
              }
            }),
            clipboard: Object.freeze({
              writeText: (text) => callHost('clipboard.writeText', { text: String(text ?? '') }),
              readText: () => callHost('clipboard.readText', {}),
              readImage: async () => {
                const res = await callHost('clipboard.readImage', {});
                if (!res) return null;
                const blob = new Blob([b64ToUint8(res.base64)], { type: res.mime || 'image/png' });
                let file = blob;
                try { file = new File([blob], res.filename || 'clipboard.png', { type: res.mime || 'image/png' }); } catch {}
                return Object.assign({}, res, { blob, file });
              },
              writeImage: async (input) => {
                let dataUrl = '';
                if (typeof input === 'string') {
                  dataUrl = input;
                } else if (typeof Blob !== 'undefined' && input instanceof Blob) {
                  const ab = await input.arrayBuffer();
                  dataUrl = 'data:' + (input.type || 'image/png') + ';base64,' + uint8ToB64(new Uint8Array(ab));
                } else {
                  throw new Error('clipboard.writeImage requires a dataUrl string or Blob');
                }
                return callHost('clipboard.writeImage', { dataUrl });
              },
            }),
            storage: Object.freeze({
              get: (key, d) => callHost('storage.get', { key: String(key), defaultValue: d }),
              set: (key, value) => callHost('storage.set', { key: String(key), value }),
              remove: (key) => callHost('storage.remove', { key: String(key) }),
              listKeys: () => callHost('storage.listKeys', {}),
              getAll: () => callHost('storage.getAll', {}),
              clear: () => callHost('storage.clear', {}),
            }),
            ui: Object.freeze({
              toast: (m, k) => callHost('ui.toast', { message: String(m ?? ''), kind: k || 'info' }),
              notify: (opts) => callHost('ui.notify', opts && typeof opts === 'object' ? opts : { title: String(opts ?? '') }),
              openSplit: (opts) => callHost('ui.openSplit', opts || {}),
              closeSplit: () => callHost('ui.closeSplit', {}),
              openPopover: (opts) => callHost('ui.openPopover', opts || {}),
              closePopover: () => callHost('ui.closePopover', {}),
              setBadge: (opts) => callHost('ui.setBadge', opts || {}),
              onCommand: (cb) => () => {},
              onFileOpened: (cb) => () => {},
              onShareReceived: (cb) => () => {},
            }),
            bus: Object.freeze({
              listServices: () => callHost('bus.listServices', {}),
              registerService: (service, methods) => callHost('bus.registerService', { service: String(service ?? ''), methods: methods && typeof methods === 'object' ? Object.keys(methods) : [] }),
              call: (service, method, args) => callHost('bus.call', { service: String(service ?? ''), method: String(method ?? ''), args: Array.isArray(args) ? args : [] }),
              broadcast: (topic, payload) => callHost('bus.broadcast', { topic: String(topic ?? ''), payload }),
              onMessage: (cb) => () => {},
            }),
            omnibox: Object.freeze({
              onQuery: (cb) => () => {},
            }),
            host: Object.freeze({
              subtitles: Object.freeze({
                getCues: () => Promise.resolve([]),
                onCue: () => () => {},
              }),
              translate: (text, targetLang) => callHost('host.translate', { text, targetLang: targetLang || 'zh-CN' }),
              llm: Object.freeze({
                chat: (messages, opts) => callHost('host.llm.chat', Object.assign({ messages: Array.isArray(messages) ? messages : [] }, opts || {})),
              }),
              archive: Object.freeze({
                zip: () => Promise.reject(new Error('host.archive is desktop-only')),
                unzip: () => Promise.reject(new Error('host.archive is desktop-only')),
              }),
              crypto: Object.freeze({
                hash: (algorithm, data) => callHost('host.crypto.hash', { algorithm: String(algorithm || 'sha256'), data }),
                hmac: (algorithm, key, data) => callHost('host.crypto.hmac', { algorithm: String(algorithm || 'sha256'), key, data }),
                randomBytes: (length) => callHost('host.crypto.randomBytes', { length: Number(length) || 32 }),
              }),
              onMcpToolCall: (toolName, cb) => () => {},
            }),
            tabs: Object.freeze({
              getActive: () => callHost('tabs.getActive', {}),
              list: () => callHost('tabs.list', {}),
              open: (url, o) => callHost('tabs.open', { url: String(url), active: !(o && o.active === false) }),
              reload: (tabId, opts) => callHost('tabs.reload', Object.assign({ tabId: tabId ? String(tabId) : '' }, opts || {})),
              close: (tabId) => callHost('tabs.close', { tabId: String(tabId ?? '') }),
              update: (tabId, patch) => callHost('tabs.update', Object.assign({ tabId: String(tabId ?? '') }, patch || {})),
              onActivated: (cb) => { if (typeof cb !== 'function') return () => {}; __tabActivatedListeners.add(cb); return () => __tabActivatedListeners.delete(cb); },
              onUpdated: (cb) => { if (typeof cb !== 'function') return () => {}; __tabUpdatedListeners.add(cb); return () => __tabUpdatedListeners.delete(cb); },
            }),
            page: Object.freeze({
              getMarkdown: (opts) => callHost('page.getMarkdown', { tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              getSelection: (opts) => callHost('page.getSelection', { tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              captureScreenshot: async (opts) => {
                const res = await callHost('page.captureScreenshot', { tabId: opts && opts.tabId ? String(opts.tabId) : undefined });
                if (!res) return null;
                const blob = new Blob([b64ToUint8(res.base64)], { type: res.mime || 'image/png' });
                let file = blob;
                try { file = new File([blob], res.filename || 'screenshot.png', { type: res.mime || 'image/png' }); } catch {}
                return Object.assign({}, res, { blob, file });
              },
              queryAll: (selector, opts) => callHost('page.queryAll', { selector: String(selector ?? ''), opts: opts || {}, tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              getPageMeta: (opts) => callHost('page.getPageMeta', { tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              replaceSelection: (text, opts) => callHost('page.replaceSelection', { text: String(text ?? ''), opts: opts || {}, tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              fill: (selector, value, opts) => callHost('page.fill', { selector: String(selector ?? ''), value: String(value ?? ''), tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              insertCss: (css, opts) => callHost('page.insertCss', { css: String(css ?? ''), id: opts && opts.id ? String(opts.id) : undefined, tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
              removeCss: (styleId, opts) => callHost('page.removeCss', { styleId: String(styleId ?? ''), tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
            }),
            downloads: Object.freeze({
              enqueue: (opts) => callHost('downloads.enqueue', opts || {}),
            }),
            files: Object.freeze({
              save: async (opts) => {
                const o = opts && typeof opts === 'object' ? opts : {};
                const filename = String(o.filename || 'export.txt');
                if (typeof Blob !== 'undefined' && o.blob instanceof Blob) {
                  const ab = await o.blob.arrayBuffer();
                  const u8 = new Uint8Array(ab);
                  let bin = '';
                  for (let i = 0; i < u8.length; i += 8192) bin += String.fromCharCode.apply(null, u8.subarray(i, i + 8192));
                  return callHost('files.save', { filename, base64: btoa(bin), mime: o.blob.type || o.mime });
                }
                return callHost('files.save', {
                  filename,
                  text: typeof o.text === 'string' ? o.text : undefined,
                  base64: typeof o.base64 === 'string' ? o.base64 : undefined,
                  mime: typeof o.mime === 'string' ? o.mime : undefined,
                });
              },
            }),
            bridge: Object.freeze({
              sendToTab: (tabId, channel, payload) => callHost('bridge.sendToTab', { tabId: tabId ? String(tabId) : '', channel: String(channel ?? ''), payload }),
              onMessage: (cb) => { if (typeof cb !== 'function') return () => {}; __bridgeListeners.add(cb); return () => __bridgeListeners.delete(cb); },
            }),
            contentScripts: Object.freeze({
              setConfig: (config) => callHost('contentScripts.setConfig', { config: config || {} }),
              getConfig: () => callHost('contentScripts.getConfig', {}),
              setGlobalCss: (rules) => callHost('contentScripts.setGlobalCss', { rules: rules || [] }),
              getGlobalCss: () => callHost('contentScripts.getGlobalCss', {}),
            }),
            netRules: Object.freeze({
              setRules: (rules) => callHost('netRules.setRules', { rules: rules || [] }),
              getRules: () => callHost('netRules.getRules', {}),
              clearRules: () => callHost('netRules.clearRules', {}),
            }),
            bookmarks: Object.freeze({
              list: (parentId) => callHost('bookmarks.list', { parentId: parentId ?? null }),
              search: (query) => callHost('bookmarks.search', { query: String(query ?? '') }),
              create: (input) => callHost('bookmarks.create', input || {}),
              update: (id, patch) => callHost('bookmarks.update', Object.assign({ id: String(id ?? '') }, patch || {})),
              remove: (id) => callHost('bookmarks.remove', { id: String(id ?? '') }),
            }),
            history: Object.freeze({
              search: (query) => callHost('history.search', query && typeof query === 'object' ? query : { text: String(query ?? '') }),
              deleteUrl: (url) => callHost('history.deleteUrl', { url: String(url ?? '') }),
              deleteRange: (range) => callHost('history.deleteRange', range || {}),
            }),
            alarms: Object.freeze({
              set: () => Promise.reject(new Error('Background alarms are desktop-only')),
              clear: () => Promise.resolve(0),
              list: () => Promise.resolve([]),
              onAlarm: () => () => {},
            }),
            kernel: Object.freeze({
              sniff: Object.freeze({
                watch: (filter, cb) => callHost('kernel.sniff.watch', { filter: filter || {} }),
                unwatch: (watchId) => callHost('kernel.sniff.unwatch', { watchId }),
                onEvent: () => () => {},
              }),
              input: Object.freeze({
                click: (x, y, opts) => callHost('kernel.input.click', { x, y, opts: opts || {} }),
                move: (x, y) => callHost('kernel.input.move', { x, y }),
                wheel: (deltaX, deltaY, opts) => callHost('kernel.input.wheel', { deltaX, deltaY, opts: opts || {} }),
                typeText: (text, opts) => callHost('kernel.input.typeText', { text: String(text ?? ''), opts: opts || {} }),
                keyPress: (key, opts) => callHost('kernel.input.keyPress', { key: String(key ?? ''), opts: opts || {} }),
              }),
              dom: Object.freeze({
                listFrames: (opts) => callHost('kernel.dom.listFrames', { tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
                queryDeep: (selector, opts) => callHost('kernel.dom.queryDeep', { selector: String(selector ?? ''), opts: opts || {}, tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
                evalInFrame: (frameId, expression, opts) => callHost('kernel.dom.evalInFrame', { frameId: String(frameId ?? ''), expression: String(expression ?? ''), tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
                setAntiDebugBypass: (enabled, opts) => callHost('kernel.dom.setAntiDebugBypass', { enabled: Boolean(enabled), tabId: opts && opts.tabId ? String(opts.tabId) : undefined }),
                captureFullPage: (opts) => callHost('kernel.dom.captureFullPage', opts || {}),
              }),
              session: Object.freeze({
                listProfiles: () => callHost('kernel.session.listProfiles', {}),
                exportBundle: (opts) => callHost('kernel.session.exportBundle', opts || {}),
                importBundle: (bundle, opts) => callHost('kernel.session.importBundle', { bundle, opts: opts || {} }),
                runInProfile: (profileId, url, opts) => callHost('kernel.session.runInProfile', { profileId: String(profileId ?? ''), url: String(url ?? ''), opts: opts || {} }),
              }),
              native: Object.freeze({
                streamDownload: async (opts) => {
                  const o = Object.assign({}, opts || {});
                  const onProg = typeof o.onProgress === 'function' ? o.onProgress : null;
                  delete o.onProgress;
                  const tid = o.taskId ? String(o.taskId) : (onProg ? ('st_' + (++__seq) + '_' + Date.now()) : undefined);
                  if (tid) o.taskId = tid;
                  if (tid && onProg) __streamProgressListeners.set(tid, onProg);
                  try { return await callHost('kernel.native.streamDownload', o); }
                  finally { if (tid && onProg) __streamProgressListeners.delete(tid); }
                },
                muxMedia: async (opts) => {
                  const o = Object.assign({}, opts || {});
                  const onProg = typeof o.onProgress === 'function' ? o.onProgress : null;
                  delete o.onProgress;
                  const tid = o.taskId ? String(o.taskId) : (onProg ? ('mx_' + (++__seq) + '_' + Date.now()) : undefined);
                  if (tid) o.taskId = tid;
                  if (tid && onProg) __muxProgressListeners.set(tid, onProg);
                  try { return await callHost('kernel.native.muxMedia', o); }
                  finally { if (tid && onProg) __muxProgressListeners.delete(tid); }
                },
                cancelTask: (taskId) => callHost('kernel.native.cancelTask', { taskId: String(taskId || '') }),
                sqlite: Object.freeze({
                  exec: (sql, params) => callHost('kernel.native.sqlite.exec', { sql: String(sql ?? ''), params: params || [] }),
                  query: (sql, params) => callHost('kernel.native.sqlite.query', { sql: String(sql ?? ''), params: params || [] }),
                  batch: (statements) => callHost('kernel.native.sqlite.batch', { statements: statements || [] }),
                }),
              }),
              peer: Object.freeze({
                listDevices: () => callHost('kernel.peer.listDevices', {}),
                dispatchTask: (opts) => callHost('kernel.peer.dispatchTask', opts || {}),
                pushInputToPeer: (opts) => callHost('kernel.peer.pushInputToPeer', opts || {}),
                onTask: (cb) => { if (typeof cb !== 'function') return () => {}; __peerTaskListeners.add(cb); return () => __peerTaskListeners.delete(cb); },
              }),
              fs: Object.freeze({
                authorizeDirectory: (opts) => callHost('kernel.fs.authorizeDirectory', opts || {}),
                listMounts: () => callHost('kernel.fs.listMounts', {}),
                revokeMount: (mountId) => callHost('kernel.fs.revokeMount', { mountId: String(mountId ?? '') }),
                readFile: (mountId, relPath, encoding) => callHost('kernel.fs.readFile', { mountId: String(mountId ?? ''), relPath: String(relPath ?? ''), encoding }),
                writeFile: (mountId, relPath, opts) => callHost('kernel.fs.writeFile', Object.assign({ mountId: String(mountId ?? ''), relPath: String(relPath ?? '') }, opts || {})),
                readDir: (mountId, relPath) => callHost('kernel.fs.readDir', { mountId: String(mountId ?? ''), relPath: relPath ? String(relPath) : '' }),
                stat: (mountId, relPath) => callHost('kernel.fs.stat', { mountId: String(mountId ?? ''), relPath: String(relPath ?? '') }),
                remove: (mountId, relPath) => callHost('kernel.fs.remove', { mountId: String(mountId ?? ''), relPath: String(relPath ?? '') }),
                watch: () => Promise.reject(new Error('fs.watch is desktop-only')),
                unwatch: () => Promise.resolve({ ok: true }),
              }),
              system: Object.freeze({
                ocr: async (opts) => {
                  const o = opts && typeof opts === 'object' ? opts : {};
                  if (typeof Blob !== 'undefined' && o.blob instanceof Blob) {
                    const ab = await o.blob.arrayBuffer();
                    const u8 = new Uint8Array(ab);
                    let bin = '';
                    for (let i = 0; i < u8.length; i += 8192) bin += String.fromCharCode.apply(null, u8.subarray(i, i + 8192));
                    return callHost('kernel.system.ocr', { base64: btoa(bin), lang: o.lang });
                  }
                  return callHost('kernel.system.ocr', o);
                },
                watchClipboard: () => Promise.reject(new Error('watchClipboard is desktop-only')),
                execBoundTool: () => Promise.reject(new Error('execBoundTool is desktop-only')),
              }),
            }),
          });
        })();
        \(prismUiScript)
        </script>
        """

        if let headRange = plugin.html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var copy = plugin.html
            copy.insert(contentsOf: "\n" + bootstrap, at: headRange.upperBound)
            return copy
        }
        return "<!DOCTYPE html><html><head>\(bootstrap)</head><body>\(plugin.html)</body></html>"
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var plugin: SidebarPluginItem
        var profile: BrowserProfile
        let syncEngine: SyncEngine
        let tabManager: TabManager
        let onToast: (String) -> Void
        let onKernelRequest: (@escaping (Bool) -> Void) -> Void
        weak var webView: WKWebView?
        private let token = UUID().uuidString
        private let wsManager = PluginWebSocketManager()
        private var pendingBridgeReplies: [String: (Result<Any?, Error>) -> Void] = [:]
        private var observerTokens: [NSObjectProtocol] = []
        private var activeNetTasks: [String: URLSessionDataTask] = [:]
        private var activeNativeTasks: [String: URLSessionTask] = [:]
        private lazy var pluginTempDir: URL = {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-plugin-temp", isDirectory: true)
                .appendingPathComponent(plugin.id.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
        }()

        /// Plugins may only touch their own temp folder and the Downloads folder. Absolute paths
        /// outside those roots used to be honoured, letting a plugin overwrite app data.
        private func resolveTempOrDocsPath(_ rawPath: String, docsDir: URL) -> URL {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@temp/") {
                let rel = String(trimmed.dropFirst("@temp/".count))
                let safeRel = DownloadPaths.sanitizedFilename(rel, fallbackURL: nil)
                try? FileManager.default.createDirectory(at: pluginTempDir, withIntermediateDirectories: true)
                return pluginTempDir.appendingPathComponent(safeRel)
            }
            if trimmed.hasPrefix("/") {
                let absolute = URL(fileURLWithPath: trimmed)
                if DownloadPaths.isContained(absolute, in: [pluginTempDir, docsDir]) {
                    return absolute
                }
            }
            let safeName = DownloadPaths.sanitizedFilename(trimmed, fallbackURL: nil)
            return docsDir.appendingPathComponent(safeName)
        }

        /// Accepts http(s) media URLs, or local files inside the plugin's own folders.
        private func resolveMediaInput(_ raw: String, docsDir: URL) -> URL? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("@temp/") {
                return resolveTempOrDocsPath(trimmed, docsDir: docsDir)
            }
            if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
                if scheme == "http" || scheme == "https" {
                    return url
                }
                if scheme == "file" {
                    return DownloadPaths.isContained(url, in: [pluginTempDir, docsDir]) ? url : nil
                }
                return nil
            }
            let local = URL(fileURLWithPath: trimmed)
            return DownloadPaths.isContained(local, in: [pluginTempDir, docsDir]) ? local : nil
        }

        @MainActor
        private func resolveTargetWebView(tabId: String?) -> WKWebView? {
            if let tid = tabId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty,
               let uuid = UUID(uuidString: tid),
               let tab = tabManager.tabs.first(where: { $0.id == uuid && $0.profileId == profile.id }) {
                return tab.webView
            }
            return tabManager.activeTab?.webView
        }

        init(
            plugin: SidebarPluginItem,
            profile: BrowserProfile,
            syncEngine: SyncEngine,
            tabManager: TabManager,
            onToast: @escaping (String) -> Void,
            onKernelRequest: @escaping (@escaping (Bool) -> Void) -> Void
        ) {
            self.plugin = plugin
            self.profile = profile
            self.syncEngine = syncEngine
            self.tabManager = tabManager
            self.onToast = onToast
            self.onKernelRequest = onKernelRequest
        }

        func registerLifecycleObservers() {
            PluginBridgeRouter.shared.registerActivePlugin(
                token: token,
                pluginId: plugin.id,
                profileId: profile.id
            ) { [weak self] eventPayload, completion in
                guard let self, let reqId = eventPayload["requestId"] as? String else {
                    completion(.failure(NSError(domain: "PrismBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Coordinator gone"])))
                    return
                }
                self.pendingBridgeReplies[reqId] = completion
                self.emitKernelEvent(eventPayload)
            }

            let tabObs = NotificationCenter.default.addObserver(
                forName: Notification.Name("PrismPluginTabActivated"),
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self, let info = note.userInfo else { return }
                let ev: [String: Any] = ["kind": "activated", "tab": info]
                if let data = try? JSONSerialization.data(withJSONObject: ev),
                   let json = String(data: data, encoding: .utf8) {
                    self.webView?.evaluateJavaScript("window.__prismPluginTabEvent && window.__prismPluginTabEvent(\(json));", completionHandler: nil)
                }
            }
            let peerObs = NotificationCenter.default.addObserver(
                forName: Notification.Name("PrismPeerTaskIncoming"),
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self, let info = note.userInfo else { return }
                self.emitKernelEvent(["kind": "peer-task", "task": info])
            }
            observerTokens = [tabObs, peerObs]
        }

        func teardown() {
            PluginBridgeRouter.shared.unregisterActivePlugin(token: token)
            wsManager.closeAll()
            for task in activeNetTasks.values { task.cancel() }
            activeNetTasks.removeAll()
            for task in activeNativeTasks.values { task.cancel() }
            activeNativeTasks.removeAll()
            try? FileManager.default.removeItem(at: pluginTempDir)
            for obs in observerTokens {
                NotificationCenter.default.removeObserver(obs)
            }
            observerTokens.removeAll()
        }

        private func emitKernelEvent(_ payload: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                self.webView?.evaluateJavaScript("window.__prismPluginKernelEvent && window.__prismPluginKernelEvent(\(json));", completionHandler: nil)
            }
        }

        private func hasPerm(_ p: String) -> Bool {
            plugin.manifest.permissions.contains(p)
        }

        private func requireKernelPerm(_ p: String, id: String) -> Bool {
            guard hasPerm(p) else {
                reply(id, ok: false, error: "Permission \(p) denied", code: "ERR_PERMISSION_DENIED")
                return false
            }
            guard plugin.kernelGranted == true else {
                reply(id, ok: false, error: "Kernel permission \(p) requires explicit user authorization", code: "ERR_KERNEL_PERMISSION_LOCKED")
                return false
            }
            return true
        }

        private static func sanitizeJSONValue(_ value: Any) -> Any {
            if value is NSNull {
                return NSNull()
            }
            if let n = value as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    return n.boolValue
                }
                let d = n.doubleValue
                return d.isFinite ? n : NSNull()
            }
            if let b = value as? Bool {
                return b
            }
            if let s = value as? String {
                return s
            }
            if let u = value as? UUID {
                return u.uuidString
            }
            if let url = value as? URL {
                return url.absoluteString
            }
            if let date = value as? Date {
                return date.timeIntervalSince1970 * 1000.0
            }
            if let arr = value as? [Any] {
                return arr.map { sanitizeJSONValue($0) }
            }
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (k, v) in dict {
                    out[k] = sanitizeJSONValue(v)
                }
                return out
            }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                if let child = mirror.children.first {
                    return sanitizeJSONValue(child.value)
                }
                return NSNull()
            }
            return String(describing: value)
        }

        private func reply(_ id: String, ok: Bool, data: Any? = nil, error: String? = nil, code: String? = nil) {
            var res: [String: Any] = ["ok": ok]
            if let data { res["data"] = Self.sanitizeJSONValue(data) }
            if let error { res["error"] = error }
            if let code { res["code"] = code }
            guard JSONSerialization.isValidJSONObject(res),
                  let jsonData = try? JSONSerialization.data(withJSONObject: res),
                  let jsonStr = String(data: jsonData, encoding: .utf8),
                  let idData = try? JSONSerialization.data(withJSONObject: [id]),
                  let idArr = String(data: idData, encoding: .utf8) else { return }
            let js = "window.__prismPluginReply && window.__prismPluginReply((\(idArr))[0], \(jsonStr));"
            Task { @MainActor in
                self.webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let id = body["id"] as? String,
                  let method = body["method"] as? String else { return }
            let params = body["params"] as? [String: Any] ?? [:]

            switch method {
            case "clipboard.writeText":
                guard hasPerm("clipboard.write") else { return reply(id, ok: false, error: "Permission clipboard.write denied") }
                UIPasteboard.general.string = params["text"] as? String ?? ""
                reply(id, ok: true, data: true)

            case "clipboard.readText":
                guard hasPerm("clipboard.read") else { return reply(id, ok: false, error: "Permission clipboard.read denied") }
                reply(id, ok: true, data: UIPasteboard.general.string ?? "")

            case "clipboard.readImage":
                guard hasPerm("clipboard.read") else { return reply(id, ok: false, error: "Permission clipboard.read denied") }
                if let img = UIPasteboard.general.image, let png = img.pngData() {
                    let b64 = png.base64EncodedString()
                    reply(id, ok: true, data: [
                        "base64": b64,
                        "dataUrl": "data:image/png;base64,\(b64)",
                        "mime": "image/png",
                        "width": Int(img.size.width),
                        "height": Int(img.size.height),
                        "sizeBytes": png.count,
                        "filename": "clipboard.png",
                    ])
                } else {
                    reply(id, ok: true, data: NSNull())
                }

            case "clipboard.writeImage":
                guard hasPerm("clipboard.write") else { return reply(id, ok: false, error: "Permission clipboard.write denied") }
                let rawDataUrl = params["dataUrl"] as? String ?? ""
                let b64Part = rawDataUrl.components(separatedBy: ",").last ?? rawDataUrl
                if let imgData = Data(base64Encoded: b64Part), let img = UIImage(data: imgData) {
                    UIPasteboard.general.image = img
                    reply(id, ok: true, data: true)
                } else {
                    reply(id, ok: true, data: false)
                }

            case "storage.get":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                let key = params["key"] as? String ?? ""
                let all = SidebarPluginStorageStore.shared.getAll(profileId: profile.id, pluginId: plugin.id)
                reply(id, ok: true, data: all[key] ?? params["defaultValue"] ?? NSNull())

            case "storage.set":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                let key = params["key"] as? String ?? ""
                SidebarPluginStorageStore.shared.setValue(profileId: profile.id, pluginId: plugin.id, key: key, value: params["value"])
                reply(id, ok: true, data: true)

            case "storage.remove":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                SidebarPluginStorageStore.shared.removeValue(profileId: profile.id, pluginId: plugin.id, key: params["key"] as? String ?? "")
                reply(id, ok: true, data: true)

            case "storage.listKeys":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                let all = SidebarPluginStorageStore.shared.getAll(profileId: profile.id, pluginId: plugin.id)
                reply(id, ok: true, data: Array(all.keys))

            case "storage.getAll":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                reply(id, ok: true, data: SidebarPluginStorageStore.shared.getAll(profileId: profile.id, pluginId: plugin.id))

            case "storage.clear":
                guard hasPerm("storage") else { return reply(id, ok: false, error: "Permission storage denied") }
                SidebarPluginStorageStore.shared.clear(profileId: profile.id, pluginId: plugin.id)
                reply(id, ok: true, data: true)

            case "ui.toast":
                guard hasPerm("toast") else { return reply(id, ok: false, error: "Permission toast denied") }
                let msg = params["message"] as? String ?? ""
                Task { @MainActor in self.onToast(msg) }
                reply(id, ok: true, data: true)

            case "tabs.getActive":
                guard hasPerm("tabs.read") else { return reply(id, ok: false, error: "Permission tabs.read denied") }
                Task { @MainActor in
                    if let t = self.tabManager.activeTab {
                        self.reply(id, ok: true, data: ["id": t.id.uuidString, "title": t.title, "url": t.urlString, "profileId": t.profileId])
                    } else {
                        self.reply(id, ok: true, data: NSNull())
                    }
                }

            case "tabs.list":
                guard hasPerm("tabs.read") else { return reply(id, ok: false, error: "Permission tabs.read denied") }
                Task { @MainActor in
                    let list = self.tabManager.tabs
                        .filter { $0.profileId == self.profile.id }
                        .map { ["id": $0.id.uuidString, "title": $0.title, "url": $0.urlString, "profileId": $0.profileId] }
                    self.reply(id, ok: true, data: list)
                }

            case "tabs.open":
                guard hasPerm("tabs.open") else { return reply(id, ok: false, error: "Permission tabs.open denied") }
                let rawUrl = (params["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: rawUrl), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                    return reply(id, ok: false, error: "Invalid URL")
                }
                let activate = (params["active"] as? Bool) ?? true
                Task { @MainActor in
                    _ = self.tabManager.createTab(url: url, profileId: self.profile.id, activate: activate)
                    self.reply(id, ok: true, data: true)
                }

            case "page.getSelection":
                guard hasPerm("page.read") else { return reply(id, ok: false, error: "Permission page.read denied") }
                let targetTabId = params["tabId"] as? String
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: "")
                    }
                    activeWv.evaluateJavaScript("String(window.getSelection ? window.getSelection().toString() : '')") { val, _ in
                        self.reply(id, ok: true, data: (val as? String) ?? "")
                    }
                }

            case "page.getMarkdown":
                guard hasPerm("page.read") else { return reply(id, ok: false, error: "Permission page.read denied") }
                let targetTabId = params["tabId"] as? String
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "error": "No active page"])
                    }
                    let js = "(() => ({ ok: true, title: document.title, url: location.href, markdown: (document.body && document.body.innerText) || '' }))()"
                    activeWv.evaluateJavaScript(js) { val, err in
                        if let dict = val as? [String: Any] {
                            self.reply(id, ok: true, data: dict)
                        } else {
                            self.reply(id, ok: true, data: ["ok": false, "error": err?.localizedDescription ?? "Extract failed"])
                        }
                    }
                }

            case "page.captureScreenshot":
                guard hasPerm("page.read") else { return reply(id, ok: false, error: "Permission page.read denied") }
                let targetTabId = params["tabId"] as? String
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: NSNull())
                    }
                    activeWv.takeSnapshot(with: nil) { image, _ in
                        guard let image, let png = image.pngData() else {
                            self.reply(id, ok: true, data: NSNull())
                            return
                        }
                        let b64 = png.base64EncodedString()
                        self.reply(id, ok: true, data: [
                            "base64": b64,
                            "dataUrl": "data:image/png;base64,\(b64)",
                            "mime": "image/png",
                            "width": Int(image.size.width),
                            "height": Int(image.size.height),
                            "sizeBytes": png.count,
                            "filename": "screenshot.png",
                        ])
                    }
                }

            case "net.request":
                guard hasPerm("net") else { return reply(id, ok: false, error: "Permission net denied") }
                handleNetRequest(id: id, params: params)

            case "net.abort":
                guard hasPerm("net") else { return reply(id, ok: false, error: "Permission net denied") }
                let reqId = (params["requestId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let task = activeNetTasks.removeValue(forKey: reqId) {
                    task.cancel()
                    reply(id, ok: true, data: true)
                } else {
                    reply(id, ok: true, data: false)
                }

            case "page.queryAll":
                guard hasPerm("page.read") else { return reply(id, ok: false, error: "Permission page.read denied") }
                let selector = params["selector"] as? String ?? ""
                let opts = params["opts"] as? [String: Any] ?? [:]
                let rawLimit = (opts["limit"] as? Int) ?? 200
                let limit = max(1, min(1000, rawLimit))
                let attrs = (opts["attrs"] as? [String]) ?? []
                let includeRect = (opts["includeRect"] as? Bool) ?? false
                let selData = (try? JSONSerialization.data(withJSONObject: [selector])) ?? Data("[\"\"]".utf8)
                let selJson = String(data: selData, encoding: .utf8) ?? "[\"\"]"
                let attrsData = (try? JSONSerialization.data(withJSONObject: attrs)) ?? Data("[]".utf8)
                let attrsJson = String(data: attrsData, encoding: .utf8) ?? "[]"
                let qJs = """
                (() => {
                  try {
                    const sel = (\(selJson))[0];
                    if (!sel.trim()) return { ok: false, items: [], error: 'Selector cannot be empty' };
                    const nodes = document.querySelectorAll(sel);
                    const wantAttrs = \(attrsJson);
                    const includeRect = \(includeRect ? "true" : "false");
                    const items = [];
                    const resolveUrl = (raw) => { if (!raw) return undefined; try { return new URL(String(raw), document.baseURI || location.href).href; } catch { return String(raw); } };
                    const len = Math.min(nodes.length, \(limit));
                    for (let i = 0; i < len; i++) {
                      const el = nodes[i];
                      const tag = (el.tagName || '').toLowerCase();
                      const text = String(el.innerText ?? el.textContent ?? '').trim().slice(0, 4000);
                      const href = el.getAttribute?.('href') ? resolveUrl(el.getAttribute('href')) : (el.href || undefined);
                      const src = el.getAttribute?.('src') ? resolveUrl(el.getAttribute('src')) : (el.currentSrc || el.src || undefined);
                      const aMap = {};
                      for (const k of wantAttrs) { const v = el.getAttribute?.(k); if (v !== null && v !== undefined) aMap[k] = String(v); }
                      const entry = { index: i, tag, text, attrs: aMap };
                      if (href) entry.href = href;
                      if (src) entry.src = src;
                      if (includeRect && el.getBoundingClientRect) { const r = el.getBoundingClientRect(); entry.rect = { x: Math.round(r.x), y: Math.round(r.y), width: Math.round(r.width), height: Math.round(r.height) }; }
                      items.push(entry);
                    }
                    return { ok: true, items };
                  } catch (e) { return { ok: false, items: [], error: String(e) }; }
                })()
                """
                let targetTabId = params["tabId"] as? String
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "items": [], "error": "No active page"])
                    }
                    activeWv.evaluateJavaScript(qJs) { val, err in
                        if let dict = val as? [String: Any] { self.reply(id, ok: true, data: dict) }
                        else { self.reply(id, ok: true, data: ["ok": false, "items": [], "error": err?.localizedDescription ?? "Query failed"]) }
                    }
                }

            case "page.getPageMeta":
                guard hasPerm("page.read") else { return reply(id, ok: false, error: "Permission page.read denied") }
                let targetTabId = params["tabId"] as? String
                let metaJs = """
                (() => {
                  try {
                    const resolveUrl = (raw) => { if (!raw) return undefined; try { return new URL(String(raw), document.baseURI || location.href).href; } catch { return undefined; } };
                    const mv = (s) => document.querySelector(s)?.getAttribute('content')?.trim() || '';
                    const canonicalUrl = resolveUrl(document.querySelector('link[rel="canonical"]')?.getAttribute('href'));
                    const description = mv('meta[name="description"]') || mv('meta[property="og:description"]') || undefined;
                    const ogImage = resolveUrl(mv('meta[property="og:image"]') || mv('meta[name="twitter:image"]'));
                    const selection = String(window.getSelection ? window.getSelection().toString() : '');
                    const images = []; const seenImg = new Set();
                    for (const img of document.querySelectorAll('img')) {
                      if (images.length >= 100) break;
                      const src = resolveUrl(img.currentSrc || img.getAttribute('src') || img.getAttribute('data-src'));
                      if (!src || seenImg.has(src)) continue;
                      const w = img.naturalWidth || img.width || 0, h = img.naturalHeight || img.height || 0;
                      if (w < 80 && h < 80) continue;
                      seenImg.add(src); images.push({ src, alt: String(img.alt || '').slice(0, 200), width: w, height: h });
                    }
                    const media = []; const seenM = new Set();
                    const addM = (type, raw, p) => { const s = resolveUrl(raw); if (!s || s.startsWith('blob:') || seenM.has(s) || media.length >= 50) return; seenM.add(s); const o = { type, src: s }; const po = resolveUrl(p); if (po) o.poster = po; media.push(o); };
                    document.querySelectorAll('video').forEach(v => { addM('video', v.currentSrc || v.getAttribute('src'), v.getAttribute('poster')); v.querySelectorAll('source').forEach(s => addM('video', s.getAttribute('src'), v.getAttribute('poster'))); });
                    document.querySelectorAll('audio').forEach(a => { addM('audio', a.currentSrc || a.getAttribute('src')); a.querySelectorAll('source').forEach(s => addM('audio', s.getAttribute('src'))); });
                    return { ok: true, title: document.title || '', url: location.href || '', canonicalUrl, description, ogImage, selection, images, media };
                  } catch (e) { return { ok: false, title: '', url: location.href || '', selection: '', images: [], media: [], error: String(e) }; }
                })()
                """
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "title": "", "url": "", "selection": "", "images": [], "media": []])
                    }
                    activeWv.evaluateJavaScript(metaJs) { val, _ in
                        self.reply(id, ok: true, data: (val as? [String: Any]) ?? ["ok": false, "title": "", "url": "", "selection": "", "images": [], "media": []])
                    }
                }

            case "page.replaceSelection":
                guard hasPerm("page.write") else { return reply(id, ok: false, error: "Permission page.write denied") }
                let targetTabId = params["tabId"] as? String
                let text = params["text"] as? String ?? ""
                let opts = params["opts"] as? [String: Any] ?? [:]
                let mode = (opts["mode"] as? String) ?? "replace"
                let fallbackClip = (opts["fallbackToClipboard"] as? Bool) ?? true
                let tData = (try? JSONSerialization.data(withJSONObject: [text, mode])) ?? Data("[\"\",\"replace\"]".utf8)
                let tJson = String(data: tData, encoding: .utf8) ?? "[\"\",\"replace\"]"
                let repJs = """
                (() => {
                  try {
                    const [text, mode] = \(tJson);
                    let el = document.activeElement;
                    while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
                    if (!el) return { ok: false, targetKind: 'none' };
                    const tag = (el.tagName || '').toLowerCase();
                    if (tag === 'input' || tag === 'textarea') {
                      const proto = tag === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                      const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
                      const cur = String(el.value || '');
                      const s = typeof el.selectionStart === 'number' ? el.selectionStart : cur.length;
                      const e = typeof el.selectionEnd === 'number' ? el.selectionEnd : cur.length;
                      const next = mode === 'append' ? cur.slice(0, e) + text + cur.slice(e) : mode === 'insert' ? cur.slice(0, s) + text + cur.slice(s) : cur.slice(0, s) + text + cur.slice(e);
                      if (setter) setter.call(el, next); else el.value = next;
                      el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
                      el.dispatchEvent(new Event('change', { bubbles: true }));
                      return { ok: true, targetKind: tag };
                    }
                    if (el.isContentEditable) {
                      el.focus();
                      document.execCommand('insertText', false, text);
                      el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
                      return { ok: true, targetKind: 'contenteditable' };
                    }
                    return { ok: false, targetKind: 'none' };
                  } catch (err) { return { ok: false, targetKind: 'none', error: String(err) }; }
                })()
                """
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        if fallbackClip { UIPasteboard.general.string = text; return self.reply(id, ok: true, data: ["ok": true, "targetKind": "clipboard"]) }
                        return self.reply(id, ok: true, data: ["ok": false, "targetKind": "none"])
                    }
                    activeWv.evaluateJavaScript(repJs) { val, _ in
                        var dict = (val as? [String: Any]) ?? ["ok": false, "targetKind": "none"]
                        if (dict["ok"] as? Bool) != true && (dict["targetKind"] as? String) == "none" && fallbackClip {
                            UIPasteboard.general.string = text
                            dict = ["ok": true, "targetKind": "clipboard"]
                        }
                        self.reply(id, ok: true, data: dict)
                    }
                }

            case "page.fill":
                guard hasPerm("page.write") else { return reply(id, ok: false, error: "Permission page.write denied") }
                let targetTabId = params["tabId"] as? String
                let sel = params["selector"] as? String ?? ""
                let valStr = params["value"] as? String ?? ""
                let fData = (try? JSONSerialization.data(withJSONObject: [sel, valStr])) ?? Data("[\"\",\"\"]".utf8)
                let fJson = String(data: fData, encoding: .utf8) ?? "[\"\",\"\"]"
                let fillJs = """
                (() => {
                  try {
                    const [sel, val] = \(fJson);
                    const el = document.querySelector(sel);
                    if (!el) return { ok: false, error: 'Element not found' };
                    const tag = (el.tagName || '').toLowerCase();
                    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
                      const proto = tag === 'textarea' ? HTMLTextAreaElement.prototype : tag === 'select' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
                      const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
                      if (setter) setter.call(el, val); else el.value = val;
                      el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: val }));
                      el.dispatchEvent(new Event('change', { bubbles: true }));
                      return { ok: true };
                    }
                    if (el.isContentEditable) { el.focus(); el.textContent = val; el.dispatchEvent(new InputEvent('input', { bubbles: true })); return { ok: true }; }
                    return { ok: false, error: 'Not editable' };
                  } catch (e) { return { ok: false, error: String(e) }; }
                })()
                """
                Task { @MainActor in
                    guard let activeWv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "error": "No active page"])
                    }
                    activeWv.evaluateJavaScript(fillJs) { val, _ in
                        self.reply(id, ok: true, data: (val as? [String: Any]) ?? ["ok": false, "error": "Fill failed"])
                    }
                }

            case "page.insertCss":
                guard hasPerm("page.write") else { return reply(id, ok: false, error: "Permission page.write denied") }
                let targetTabId = params["tabId"] as? String
                let css = params["css"] as? String ?? ""
                let styleId = (params["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sid = (styleId?.isEmpty == false) ? styleId! : String(UUID().uuidString.prefix(8))
                let domId = "prism-plugin-css-\(plugin.id)-\(sid)"
                let cData = (try? JSONSerialization.data(withJSONObject: [domId, css])) ?? Data("[\"\",\"\"]".utf8)
                let cJson = String(data: cData, encoding: .utf8) ?? "[\"\",\"\"]"
                let cssJs = """
                (() => {
                  const [domId, css] = \(cJson);
                  let st = document.getElementById(domId);
                  if (!st) { st = document.createElement('style'); st.id = domId; (document.head || document.documentElement).appendChild(st); }
                  st.textContent = css;
                  return true;
                })()
                """
                Task { @MainActor in
                    self.resolveTargetWebView(tabId: targetTabId)?.evaluateJavaScript(cssJs, completionHandler: nil)
                    self.reply(id, ok: true, data: ["ok": true, "styleId": sid])
                }

            case "page.removeCss":
                guard hasPerm("page.write") else { return reply(id, ok: false, error: "Permission page.write denied") }
                let targetTabId = params["tabId"] as? String
                let sid = params["styleId"] as? String ?? ""
                let domId = "prism-plugin-css-\(plugin.id)-\(sid)"
                let rData = (try? JSONSerialization.data(withJSONObject: [domId])) ?? Data("[\"\"]".utf8)
                let rJson = String(data: rData, encoding: .utf8) ?? "[\"\"]"
                Task { @MainActor in
                    self.resolveTargetWebView(tabId: targetTabId)?.evaluateJavaScript("(() => { const el = document.getElementById((\(rJson))[0]); if (el) { el.remove(); return true; } return false; })()", completionHandler: nil)
                    self.reply(id, ok: true, data: true)
                }

            case "downloads.enqueue":
                guard hasPerm("downloads") else { return reply(id, ok: false, error: "Permission downloads denied") }
                let rawUrl = (params["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let dlUrl = URL(string: rawUrl), let scheme = dlUrl.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                    return reply(id, ok: true, data: ["ok": false, "error": "Invalid URL"])
                }
                let fname = params["filename"] as? String
                let headers = params["headers"] as? [String: String]
                let referer = params["referer"] as? String
                Task { @MainActor in
                    let res = await self.tabManager.enqueueDirectDownload(url: dlUrl, profileId: self.profile.id, filename: fname, headers: headers, referer: referer)
                    var out: [String: Any] = ["ok": res.ok]
                    if let did = res.downloadId { out["downloadId"] = did }
                    if let err = res.error { out["error"] = err }
                    self.reply(id, ok: true, data: out)
                }

            case "permissions.getStatus":
                let kernelPerms = plugin.manifest.permissions.filter { $0.hasPrefix("kernel.") }
                let granted = plugin.kernelGranted == true
                let lockedKernel = granted ? [] : kernelPerms
                reply(id, ok: true, data: [
                    "standard": plugin.manifest.permissions.filter { !$0.hasPrefix("kernel.") },
                    "kernel": kernelPerms,
                    "lockedKernel": lockedKernel,
                    "kernelGranted": granted,
                    "kernelUnlocked": lockedKernel.isEmpty,
                ])

            case "permissions.requestKernelAccess":
                let kernelPerms = plugin.manifest.permissions.filter { $0.hasPrefix("kernel.") }
                if kernelPerms.isEmpty {
                    return reply(id, ok: true, data: ["granted": false, "kernelPermissions": []])
                }
                if plugin.kernelGranted == true {
                    return reply(id, ok: true, data: ["granted": true, "kernelPermissions": kernelPerms])
                }
                Task { @MainActor in
                    self.onKernelRequest { granted in
                        if granted {
                            self.plugin.kernelGranted = true
                        }
                        self.reply(id, ok: true, data: ["granted": granted, "kernelPermissions": kernelPerms])
                    }
                }

            case "kernel.sniff.watch", "kernel.sniff.unwatch":
                guard requireKernelPerm("kernel.sniff", id: id) else { return }
                reply(id, ok: true, data: ["ok": false, "unsupported": true, "error": "CDP network body sniffing is desktop-only; use net.request with unsafeHeaders on iOS"])

            case "kernel.input.click":
                guard requireKernelPerm("kernel.input", id: id) else { return }
                let x = params["x"] as? Double ?? 0
                let y = params["y"] as? Double ?? 0
                let js = "(() => { const el = document.elementFromPoint(\(x), \(y)); if (!el) return { ok: false, error: 'No element at point' }; el.focus && el.focus(); el.click && el.click(); return { ok: true, mode: 'responder-lite' }; })()"
                Task { @MainActor in
                    self.tabManager.activeTab?.webView?.evaluateJavaScript(js) { val, _ in
                        self.reply(id, ok: true, data: val ?? ["ok": true, "mode": "responder-lite"])
                    }
                }

            case "kernel.input.move", "kernel.input.wheel":
                guard requireKernelPerm("kernel.input", id: id) else { return }
                reply(id, ok: true, data: ["ok": true, "mode": "responder-lite"])

            case "kernel.input.typeText":
                guard requireKernelPerm("kernel.input", id: id) else { return }
                let text = params["text"] as? String ?? ""
                let tData = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
                let tJson = String(data: tData, encoding: .utf8) ?? "[\"\"]"
                let js = "(() => { const v = (\(tJson))[0]; const el = document.activeElement; if (el && 'value' in el) { el.value = (el.value || '') + v; el.dispatchEvent(new Event('input', { bubbles: true })); } return { ok: true, mode: 'responder-lite' }; })()"
                Task { @MainActor in
                    self.tabManager.activeTab?.webView?.evaluateJavaScript(js) { val, _ in
                        self.reply(id, ok: true, data: val ?? ["ok": true, "mode": "responder-lite"])
                    }
                }

            case "kernel.input.keyPress":
                guard requireKernelPerm("kernel.input", id: id) else { return }
                let key = params["key"] as? String ?? "Enter"
                let kData = (try? JSONSerialization.data(withJSONObject: [key])) ?? Data("[\"Enter\"]".utf8)
                let kJson = String(data: kData, encoding: .utf8) ?? "[\"Enter\"]"
                let js = "(() => { const k = (\(kJson))[0]; const el = document.activeElement || document.body; el.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true })); el.dispatchEvent(new KeyboardEvent('keyup', { key: k, bubbles: true })); return { ok: true, mode: 'responder-lite' }; })()"
                Task { @MainActor in
                    self.tabManager.activeTab?.webView?.evaluateJavaScript(js) { val, _ in
                        self.reply(id, ok: true, data: val ?? ["ok": true, "mode": "responder-lite"])
                    }
                }

            case "kernel.dom.listFrames", "kernel.dom.queryDeep", "kernel.dom.setAntiDebugBypass":
                guard requireKernelPerm("kernel.dom", id: id) else { return }
                reply(id, ok: true, data: ["ok": false, "unsupported": true, "error": "Deep cross-origin frame/CDP DOM pierce is desktop-only"])

            case "kernel.dom.evalInFrame":
                guard requireKernelPerm("kernel.dom", id: id) else { return }
                let targetTabId = params["tabId"] as? String
                let frameId = (params["frameId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let expression = params["expression"] as? String ?? ""
                guard frameId.isEmpty || frameId == "main" || frameId == "0" else {
                    return reply(id, ok: true, data: ["ok": false, "unsupported": true, "error": "Subframe evalInFrame is desktop-only; pass empty frameId for main frame on iOS"])
                }
                Task { @MainActor in
                    guard let wv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "error": "No active tab"])
                    }
                    wv.evaluateJavaScript(expression, in: nil, in: .page) { result in
                        switch result {
                        case .success(let val):
                            let safe = Self.sanitizeJSONValue(val)
                            self.reply(id, ok: true, data: ["ok": true, "result": safe, "value": safe])
                        case .failure(let err):
                            self.reply(id, ok: true, data: ["ok": false, "error": err.localizedDescription])
                        }
                    }
                }

            case "kernel.dom.captureFullPage":
                guard requireKernelPerm("kernel.dom", id: id) else { return }
                let targetTabId = params["tabId"] as? String
                let fmt = (params["format"] as? String ?? "png").lowercased()
                Task { @MainActor in
                    guard let wv = self.resolveTargetWebView(tabId: targetTabId) else {
                        return self.reply(id, ok: true, data: ["ok": false, "error": "No active tab"])
                    }
                    if fmt == "pdf" {
                        wv.createPDF { result in
                            switch result {
                            case .success(let data):
                                self.reply(id, ok: true, data: ["ok": true, "base64": data.base64EncodedString(), "mime": "application/pdf", "bytes": data.count])
                            case .failure(let err):
                                self.reply(id, ok: true, data: ["ok": false, "error": err.localizedDescription])
                            }
                        }
                    } else {
                        let cfg = WKSnapshotConfiguration()
                        wv.takeSnapshot(with: cfg) { img, err in
                            if let img, let png = img.pngData() {
                                self.reply(id, ok: true, data: ["ok": true, "base64": png.base64EncodedString(), "mime": "image/png", "bytes": png.count])
                            } else {
                                self.reply(id, ok: true, data: ["ok": false, "error": err?.localizedDescription ?? "Snapshot failed"])
                            }
                        }
                    }
                }

            case "kernel.session.listProfiles":
                guard requireKernelPerm("kernel.session", id: id) else { return }
                let list = syncEngine.profiles.map { ["id": $0.id, "name": $0.name, "isActive": $0.id == profile.id] }
                reply(id, ok: true, data: list)

            case "kernel.session.exportBundle":
                guard requireKernelPerm("kernel.session", id: id) else { return }
                let targetPid = (params["profileId"] as? String) ?? profile.id
                let domainFilter = (params["domain"] as? String)?.lowercased()
                Task { @MainActor in
                    let targetProfile = self.syncEngine.profiles.first(where: { $0.id == targetPid }) ?? self.profile
                    let store = ProfileDataStoreRegistry.shared.dataStore(for: targetProfile).httpCookieStore
                    store.getAllCookies { cookies in
                        let filtered = cookies.filter { c in
                            if let d = domainFilter, !d.isEmpty {
                                return c.domain.lowercased().contains(d)
                            }
                            return true
                        }
                        let mapped: [[String: Any]] = filtered.map { c in
                            [
                                "name": c.name,
                                "value": c.value,
                                "domain": c.domain,
                                "path": c.path,
                                "secure": c.isSecure,
                                "httpOnly": c.isHTTPOnly,
                                "sameSite": "lax",
                                "expirationDate": c.expiresDate?.timeIntervalSince1970 ?? 0,
                            ]
                        }
                        self.reply(id, ok: true, data: [
                            "version": 1,
                            "profileId": targetPid,
                            "exportedAt": Int(Date().timeIntervalSince1970 * 1000),
                            "cookies": mapped,
                        ])
                    }
                }

            case "kernel.session.importBundle":
                guard requireKernelPerm("kernel.session", id: id) else { return }
                let targetPid = (params["profileId"] as? String) ?? profile.id
                let bundle = params["bundle"] as? [String: Any] ?? [:]
                let rawCookies = bundle["cookies"] as? [[String: Any]] ?? []
                Task { @MainActor in
                    let targetProfile = self.syncEngine.profiles.first(where: { $0.id == targetPid }) ?? self.profile
                    let store = ProfileDataStoreRegistry.shared.dataStore(for: targetProfile).httpCookieStore
                    var count = 0
                    for c in rawCookies {
                        guard let name = c["name"] as? String,
                              let value = c["value"] as? String,
                              let domain = c["domain"] as? String else { continue }
                        var props: [HTTPCookiePropertyKey: Any] = [
                            .name: name,
                            .value: value,
                            .domain: domain,
                            .path: (c["path"] as? String) ?? "/",
                        ]
                        if (c["secure"] as? Bool) == true { props[.secure] = "TRUE" }
                        if let exp = c["expirationDate"] as? Double, exp > 0 {
                            props[.expires] = Date(timeIntervalSince1970: exp)
                        }
                        if let cookie = HTTPCookie(properties: props) {
                            store.setCookie(cookie)
                            count += 1
                        }
                    }
                    self.reply(id, ok: true, data: ["ok": true, "imported": count])
                }

            case "kernel.session.runInProfile":
                guard requireKernelPerm("kernel.session", id: id) else { return }
                let targetUrl = params["url"] as? String ?? ""
                let method = (params["opts"] as? [String: Any])?["method"] as? String ?? "GET"
                guard let url = URL(string: targetUrl) else {
                    return reply(id, ok: true, data: ["ok": false, "status": 0, "headers": [:], "body": "", "error": "Invalid URL"])
                }
                var req = URLRequest(url: url)
                req.httpMethod = method.uppercased()
                ProfileNetworkSessions.shared.session(for: profile).dataTask(with: req) { data, resp, err in
                    if let err {
                        return self.reply(id, ok: true, data: ["ok": false, "status": 0, "headers": [:], "body": "", "error": err.localizedDescription])
                    }
                    let http = resp as? HTTPURLResponse
                    let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    self.reply(id, ok: true, data: ["ok": (200..<300).contains(http?.statusCode ?? 0), "status": http?.statusCode ?? 0, "headers": [:], "body": text])
                }.resume()

            case "kernel.native.streamDownload":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let rawUrl = (params["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let dlUrl = URL(string: rawUrl) else {
                    return reply(id, ok: true, data: ["ok": false, "bytesWritten": 0, "resumed": false, "error": "Invalid URL"])
                }
                let fname = (params["filename"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let defaultName = dlUrl.lastPathComponent.isEmpty ? "download.bin" : dlUrl.lastPathComponent
                let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let outUrl = resolveTempOrDocsPath(fname?.isEmpty == false ? fname! : defaultName, docsDir: docsDir)
                let taskId = (params["taskId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resumeIfExists = (params["resumeIfExists"] as? Bool) ?? true
                let existingBytes: Int64 = (resumeIfExists && FileManager.default.fileExists(atPath: outUrl.path))
                    ? ((try? FileManager.default.attributesOfItem(atPath: outUrl.path)[.size] as? Int64) ?? 0)
                    : 0
                var req = URLRequest(url: dlUrl)
                if existingBytes > 0 {
                    req.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
                }
                if let hdrs = params["headers"] as? [String: String] {
                    for (k, v) in hdrs { req.setValue(v, forHTTPHeaderField: k) }
                }
                // Download to a temp file and move/append it in 1 MB chunks: the old data task held
                // the whole response in memory, which gets large videos killed by the system.
                let session = ProfileNetworkSessions.shared.session(for: profile)
                let task = session.downloadTask(with: req) { tmpUrl, resp, err in
                    if !taskId.isEmpty {
                        DispatchQueue.main.async { self.activeNativeTasks.removeValue(forKey: taskId) }
                    }
                    if let err {
                        return self.reply(id, ok: true, data: ["ok": false, "bytesWritten": existingBytes, "resumed": false, "error": err.localizedDescription])
                    }
                    let http = resp as? HTTPURLResponse
                    let status = http?.statusCode ?? 200
                    guard let tmpUrl, (200..<300).contains(status) else {
                        return self.reply(id, ok: true, data: ["ok": false, "bytesWritten": existingBytes, "resumed": false, "error": "HTTP \(status)"])
                    }
                    do {
                        let written: Int64
                        let resumed: Bool
                        let added = (try? FileManager.default.attributesOfItem(atPath: tmpUrl.path)[.size] as? Int64) ?? 0
                        if status == 206 && existingBytes > 0 {
                            let reader = try FileHandle(forReadingFrom: tmpUrl)
                            let writer = try FileHandle(forWritingTo: outUrl)
                            defer {
                                try? reader.close()
                                try? writer.close()
                            }
                            try writer.seekToEnd()
                            while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                                try writer.write(contentsOf: chunk)
                            }
                            written = existingBytes + added
                            resumed = true
                        } else {
                            if FileManager.default.fileExists(atPath: outUrl.path) {
                                try FileManager.default.removeItem(at: outUrl)
                            }
                            try FileManager.default.moveItem(at: tmpUrl, to: outUrl)
                            written = added
                            resumed = false
                        }
                        if !taskId.isEmpty {
                            self.emitKernelEvent([
                                "kind": "stream-progress",
                                "taskId": taskId,
                                "percent": 100,
                                "transferredBytes": written,
                                "receivedBytes": written,
                                "totalBytes": written,
                                "speedBps": 0,
                            ])
                        }
                        self.reply(id, ok: true, data: ["ok": true, "filePath": outUrl.path, "bytesWritten": written, "resumed": resumed])
                    } catch {
                        self.reply(id, ok: true, data: ["ok": false, "bytesWritten": 0, "resumed": false, "error": error.localizedDescription])
                    }
                }
                if !taskId.isEmpty { activeNativeTasks[taskId] = task }
                task.resume()

            case "kernel.native.muxMedia":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let rawV = params["videoPath"] as? String ?? (params["videoUrl"] as? String ?? "")
                let rawA = params["audioPath"] as? String ?? (params["audioUrl"] as? String ?? "")
                guard let vUrl = resolveMediaInput(rawV, docsDir: docsDir) else {
                    return reply(id, ok: true, data: ["ok": false, "engine": "avfoundation", "error": "Invalid videoUrl"])
                }
                let aUrl: URL? = rawA.isEmpty ? nil : resolveMediaInput(rawA, docsDir: docsDir)
                if !rawA.isEmpty && aUrl == nil {
                    return reply(id, ok: true, data: ["ok": false, "engine": "avfoundation", "error": "Invalid audioUrl"])
                }
                let rawOut = (params["outputFilename"] as? String) ?? (params["outputPath"] as? String) ?? "muxed.mp4"
                let outName = URL(fileURLWithPath: rawOut.hasPrefix("@temp/") ? resolveTempOrDocsPath(rawOut, docsDir: docsDir).path : rawOut).lastPathComponent
                let taskId = (params["taskId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let deleteInputs = (params["deleteInputs"] as? Bool) == true
                let muxSession = ProfileNetworkSessions.shared.session(for: profile)
                Task {
                    let res = await PluginMediaMuxer.mux(videoUrl: vUrl, audioUrl: aUrl, headers: params["headers"] as? [String: String], outputFilename: outName, session: muxSession)
                    if res.ok && deleteInputs {
                        for candidate in [vUrl, aUrl].compactMap({ $0 })
                        where DownloadPaths.isContained(candidate, in: [self.pluginTempDir, docsDir]) {
                            try? FileManager.default.removeItem(at: candidate)
                        }
                    }
                    if res.ok && !taskId.isEmpty {
                        self.emitKernelEvent([
                            "kind": "mux-progress",
                            "taskId": taskId,
                            "percent": 100,
                            "transferredBytes": 0,
                        ])
                    }
                    var out: [String: Any] = ["ok": res.ok, "engine": "avfoundation"]
                    if let fp = res.filePath { out["outputPath"] = fp }
                    if let err = res.error { out["error"] = err }
                    self.reply(id, ok: true, data: out)
                }

            case "kernel.native.cancelTask":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let taskId = (params["taskId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let task = activeNativeTasks.removeValue(forKey: taskId) {
                    task.cancel()
                    reply(id, ok: true, data: true)
                } else {
                    reply(id, ok: true, data: false)
                }

            case "kernel.native.sqlite.exec":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let sql = params["sql"] as? String ?? ""
                let sqlParams = params["params"] as? [Any] ?? []
                do {
                    let res = try PluginSqliteStore.shared.exec(profileId: profile.id, pluginId: plugin.id, sql: sql, params: sqlParams)
                    reply(id, ok: true, data: res)
                } catch {
                    reply(id, ok: true, data: ["ok": false, "changes": 0, "error": error.localizedDescription])
                }

            case "kernel.native.sqlite.query":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let sql = params["sql"] as? String ?? ""
                let sqlParams = params["params"] as? [Any] ?? []
                do {
                    let res = try PluginSqliteStore.shared.query(profileId: profile.id, pluginId: plugin.id, sql: sql, params: sqlParams)
                    reply(id, ok: true, data: res)
                } catch {
                    reply(id, ok: true, data: ["ok": false, "rows": [], "error": error.localizedDescription])
                }

            case "kernel.native.sqlite.batch":
                guard requireKernelPerm("kernel.native", id: id) else { return }
                let statements = params["statements"] as? [[String: Any]] ?? []
                do {
                    let res = try PluginSqliteStore.shared.batch(profileId: profile.id, pluginId: plugin.id, statements: statements)
                    reply(id, ok: true, data: res)
                } catch {
                    reply(id, ok: true, data: ["ok": false, "results": 0, "error": error.localizedDescription])
                }

            case "kernel.peer.listDevices":
                guard requireKernelPerm("kernel.peer", id: id) else { return }
                let list: [[String: Any]] = [[
                    "id": syncEngine.deviceId,
                    "name": syncEngine.deviceName,
                    "platform": "ios",
                    "online": true,
                ]]
                reply(id, ok: true, data: list)

            case "kernel.peer.dispatchTask":
                guard requireKernelPerm("kernel.peer", id: id) else { return }
                let taskId = UUID().uuidString
                let taskObj: [String: Any] = [
                    "id": taskId,
                    "pluginId": plugin.id,
                    "fromDeviceId": syncEngine.deviceId,
                    "fromDeviceName": syncEngine.deviceName,
                    "fromPlatform": "ios",
                    "targetPlatform": params["targetPlatform"] as? String ?? "desktop",
                    "action": params["action"] as? String ?? "",
                    "payload": Self.sanitizeJSONValue(params["payload"] ?? [:]),
                    "createdAt": Int(Date().timeIntervalSince1970 * 1000),
                ]
                guard JSONSerialization.isValidJSONObject(taskObj),
                      let jsonData = try? JSONSerialization.data(withJSONObject: taskObj),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return reply(id, ok: true, data: ["ok": false, "error": "Failed to serialize task"])
                }
                let targetPlatform = (params["targetPlatform"] as? String) ?? "desktop"
                Task {
                    let ok = await HandoffService.shared.pushPeerTask(taskJson: jsonStr, targetPlatform: targetPlatform, syncEngine: self.syncEngine)
                    var out: [String: Any] = ["ok": ok]
                    if ok { out["taskId"] = taskId } else { out["error"] = "Peer dispatch failed" }
                    self.reply(id, ok: true, data: out)
                }

            case "kernel.peer.pushInputToPeer":
                guard requireKernelPerm("kernel.peer", id: id) else { return }
                let taskId = UUID().uuidString
                let taskObj: [String: Any] = [
                    "id": taskId,
                    "pluginId": plugin.id,
                    "fromDeviceId": syncEngine.deviceId,
                    "fromDeviceName": syncEngine.deviceName,
                    "fromPlatform": "ios",
                    "targetPlatform": "desktop",
                    "action": "host:push-input",
                    "payload": [
                        "text": params["text"] as? String ?? "",
                        "submit": (params["submit"] as? Bool) ?? false,
                    ],
                    "createdAt": Int(Date().timeIntervalSince1970 * 1000),
                ]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: taskObj),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return reply(id, ok: true, data: ["ok": false, "error": "Failed to serialize input task"])
                }
                Task {
                    let ok = await HandoffService.shared.pushPeerTask(taskJson: jsonStr, targetPlatform: "desktop", syncEngine: self.syncEngine)
                    var out: [String: Any] = ["ok": ok]
                    if !ok { out["error"] = "Peer push failed" }
                    self.reply(id, ok: true, data: out)
                }

            case "files.save":
                guard hasPerm("files.save") else { return reply(id, ok: false, error: "Permission files.save denied") }
                let rawName = (params["filename"] as? String ?? "export.txt").trimmingCharacters(in: .whitespacesAndNewlines)
                let safeName = (rawName as NSString).lastPathComponent.isEmpty ? "export.txt" : (rawName as NSString).lastPathComponent
                let fileData: Data
                if let b64 = params["base64"] as? String, let d = Data(base64Encoded: b64) {
                    fileData = d
                } else if let text = params["text"] as? String {
                    fileData = Data(text.utf8)
                } else {
                    return reply(id, ok: false, error: "files.save requires text or base64")
                }
                let outUrl = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
                do {
                    try fileData.write(to: outUrl, options: .atomic)
                    Task { @MainActor in
                        BrowserRootView.presentSystemShareSheet(items: [outUrl])
                        self.reply(id, ok: true, data: ["ok": true, "filename": safeName])
                    }
                } catch {
                    reply(id, ok: false, error: error.localizedDescription)
                }

            case "ui.notify":
                guard hasPerm("toast") || hasPerm("alarms") else { return reply(id, ok: false, error: "Permission toast denied") }
                let title = (params["title"] as? String) ?? plugin.manifest.name
                let body = (params["body"] as? String) ?? ""
                let silent = (params["silent"] as? Bool) ?? false
                Task { @MainActor in
                    let res = await PluginNotificationService.shared.notify(pluginId: self.plugin.id, pluginName: self.plugin.manifest.name, title: title, body: body, silent: silent)
                    self.reply(id, ok: true, data: res)
                }

            case "bridge.sendToTab":
                guard hasPerm("bridge") else { return reply(id, ok: false, error: "Permission bridge denied") }
                let channel = params["channel"] as? String ?? ""
                let payload = params["payload"]
                Task { @MainActor in
                    let targetWv = self.tabManager.activeTab?.webView
                    PluginBridgeRouter.shared.sendToTab(pluginId: self.plugin.id, profileId: self.profile.id, webView: targetWv, channel: channel, payload: payload) { result in
                        switch result {
                        case .success(let val):
                            self.reply(id, ok: true, data: ["ok": true, "data": Self.sanitizeJSONValue(val ?? NSNull())])
                        case .failure(let err):
                            self.reply(id, ok: true, data: ["ok": false, "error": err.localizedDescription])
                        }
                    }
                }

            case "bridge.reply":
                guard hasPerm("bridge") else { return reply(id, ok: false, error: "Permission bridge denied") }
                let reqId = params["requestId"] as? String ?? ""
                let ok = params["ok"] as? Bool ?? true
                let data = params["data"]
                let errStr = params["error"] as? String
                if let cb = pendingBridgeReplies.removeValue(forKey: reqId) {
                    if ok {
                        cb(.success(data))
                    } else {
                        cb(.failure(NSError(domain: "PrismBridge", code: 4, userInfo: [NSLocalizedDescriptionKey: errStr ?? "Bridge error"])))
                    }
                }
                reply(id, ok: true, data: ["ok": true])

            case "contentScripts.setConfig":
                guard hasPerm("contentScripts") else { return reply(id, ok: false, error: "Permission contentScripts denied") }
                let cfg = params["config"] as? [String: Any] ?? [:]
                Task { @MainActor in
                    PluginContentScriptEngine.shared.setConfig(profileId: self.profile.id, pluginId: self.plugin.id, config: cfg)
                    self.tabManager.reapplyUserscriptsToAllTabs()
                    self.reply(id, ok: true, data: ["ok": true])
                }

            case "contentScripts.getConfig":
                guard hasPerm("contentScripts") else { return reply(id, ok: false, error: "Permission contentScripts denied") }
                Task { @MainActor in
                    let cfg = PluginContentScriptEngine.shared.getConfig(profileId: self.profile.id, pluginId: self.plugin.id)
                    self.reply(id, ok: true, data: cfg)
                }

            case "contentScripts.setGlobalCss":
                guard hasPerm("contentScripts") else { return reply(id, ok: false, error: "Permission contentScripts denied") }
                let rawRules = params["rules"] as? [[String: Any]] ?? []
                let rules = rawRules.compactMap { r -> PrismPluginGlobalCssRuleItem? in
                    guard let matches = r["matches"] as? [String], let css = r["css"] as? String else { return nil }
                    return PrismPluginGlobalCssRuleItem(matches: matches, css: css)
                }
                Task { @MainActor in
                    PluginContentScriptEngine.shared.setGlobalCss(profileId: self.profile.id, pluginId: self.plugin.id, rules: rules)
                    self.tabManager.reapplyUserscriptsToAllTabs()
                    self.reply(id, ok: true, data: ["ok": true])
                }

            case "contentScripts.getGlobalCss":
                guard hasPerm("contentScripts") else { return reply(id, ok: false, error: "Permission contentScripts denied") }
                Task { @MainActor in
                    let rules = PluginContentScriptEngine.shared.getGlobalCss(profileId: self.profile.id, pluginId: self.plugin.id)
                    self.reply(id, ok: true, data: rules.map { ["matches": $0.matches, "css": $0.css] })
                }

            case "netRules.setRules":
                guard hasPerm("netRules") else { return reply(id, ok: false, error: "Permission netRules denied") }
                let rules = params["rules"] as? [[String: Any]] ?? []
                Task { @MainActor in
                    let res = await PluginNetRulesEngine.shared.setRules(profileId: self.profile.id, pluginId: self.plugin.id, rules: rules)
                    self.tabManager.reapplyPluginNetRulesToAllTabs()
                    self.reply(id, ok: true, data: ["ok": res.ok, "warnings": res.warnings])
                }

            case "netRules.getRules":
                guard hasPerm("netRules") else { return reply(id, ok: false, error: "Permission netRules denied") }
                Task { @MainActor in
                    let rules = PluginNetRulesEngine.shared.getRules(profileId: self.profile.id, pluginId: self.plugin.id)
                    self.reply(id, ok: true, data: rules)
                }

            case "netRules.clearRules":
                guard hasPerm("netRules") else { return reply(id, ok: false, error: "Permission netRules denied") }
                Task { @MainActor in
                    PluginNetRulesEngine.shared.clearRules(profileId: self.profile.id, pluginId: self.plugin.id)
                    self.tabManager.reapplyPluginNetRulesToAllTabs()
                    self.reply(id, ok: true, data: ["ok": true])
                }

            case "tabs.close":
                guard hasPerm("tabs.manage") else { return reply(id, ok: false, error: "Permission tabs.manage denied") }
                let tid = params["tabId"] as? String ?? ""
                Task { @MainActor in
                    if let uuid = UUID(uuidString: tid), self.tabManager.tabs.contains(where: { $0.id == uuid && $0.profileId == self.profile.id }) {
                        self.tabManager.closeTab(uuid)
                        self.reply(id, ok: true, data: ["ok": true])
                    } else {
                        self.reply(id, ok: true, data: ["ok": false])
                    }
                }

            case "tabs.reload":
                guard hasPerm("tabs.manage") else { return reply(id, ok: false, error: "Permission tabs.manage denied") }
                Task { @MainActor in
                    self.tabManager.activeTab?.webView?.reload()
                    self.reply(id, ok: true, data: ["ok": true])
                }

            case "tabs.update":
                guard hasPerm("tabs.manage") else { return reply(id, ok: false, error: "Permission tabs.manage denied") }
                let tid = params["tabId"] as? String ?? ""
                let urlStr = (params["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let urlStr, !urlStr.lowercased().hasPrefix("http://"), !urlStr.lowercased().hasPrefix("https://") {
                    return reply(id, ok: false, error: "tabs.update url only permits http:// or https://")
                }
                Task { @MainActor in
                    let target = UUID(uuidString: tid).flatMap { uuid in self.tabManager.tabs.first(where: { $0.id == uuid && $0.profileId == self.profile.id }) } ?? self.tabManager.activeTab
                    if let target, let urlStr, let u = URL(string: urlStr) {
                        self.tabManager.load(url: u, in: target)
                    }
                    self.reply(id, ok: true, data: ["ok": target != nil])
                }

            case "bookmarks.list":
                guard hasPerm("bookmarks") else { return reply(id, ok: false, error: "Permission bookmarks denied") }
                let parentId = params["parentId"] as? String
                let list: [[String: Any]] = syncEngine.bookmarks.filter { parentId == nil ? true : $0.parentId == parentId }.map {
                    ["id": $0.id, "title": $0.title, "url": $0.url, "type": $0.type ?? "url", "parentId": ($0.parentId as Any?) ?? NSNull()]
                }
                reply(id, ok: true, data: list)

            case "bookmarks.search":
                guard hasPerm("bookmarks") else { return reply(id, ok: false, error: "Permission bookmarks denied") }
                let q = (params["query"] as? String ?? "").lowercased()
                let list = syncEngine.bookmarks.filter { q.isEmpty || $0.title.lowercased().contains(q) || ($0.url ?? "").lowercased().contains(q) }.map {
                    ["id": $0.id, "title": $0.title, "url": $0.url ?? "", "type": $0.type ?? "url"]
                }
                reply(id, ok: true, data: list)

            case "bookmarks.create":
                guard hasPerm("bookmarks") else { return reply(id, ok: false, error: "Permission bookmarks denied") }
                let title = params["title"] as? String ?? "Untitled"
                let url = params["url"] as? String
                let parentId = params["parentId"] as? String
                let item = BookmarkItem(id: UUID().uuidString, type: url != nil ? "url" : "folder", parentId: parentId, title: title, url: url ?? "", createdAt: Date().timeIntervalSince1970 * 1000)
                syncEngine.markBookmarkChanged(item)
                reply(id, ok: true, data: ["id": item.id, "title": item.title, "url": item.url ?? ""])

            case "bookmarks.remove":
                guard hasPerm("bookmarks") else { return reply(id, ok: false, error: "Permission bookmarks denied") }
                let bid = params["id"] as? String ?? ""
                if let targetBm = syncEngine.bookmarks.first(where: { $0.id == bid }) {
                    syncEngine.recordDeletedBookmark(targetBm)
                }
                reply(id, ok: true, data: ["ok": true])

            case "history.search":
                guard hasPerm("history") else { return reply(id, ok: false, error: "Permission history denied") }
                let q = (params["text"] as? String ?? "").lowercased()
                let maxR = min(1000, max(1, (params["maxResults"] as? Int) ?? 100))
                let items = Array(syncEngine.history.filter { $0.profileId == profile.id && (q.isEmpty || $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q)) }.prefix(maxR))
                reply(id, ok: true, data: items.map { ["id": $0.id, "title": $0.title, "url": $0.url, "visitedAt": $0.visitedAt] })

            case "history.deleteUrl":
                guard hasPerm("history") else { return reply(id, ok: false, error: "Permission history denied") }
                let targetUrl = params["url"] as? String ?? ""
                let matches = syncEngine.history.filter { $0.profileId == profile.id && $0.url == targetUrl }
                for m in matches { syncEngine.recordDeletedHistory(m) }
                reply(id, ok: true, data: ["deleted": matches.count])

            case "net.ws.open":
                guard hasPerm("net") else { return reply(id, ok: false, error: "Permission net denied") }
                let wsUrl = params["url"] as? String ?? ""
                let protos = params["protocols"] as? [String]
                let headers = params["headers"] as? [String: String]
                let proxySpec = params["proxy"] as? String
                Task { @MainActor in
                    do {
                        let sid = try self.wsManager.open(urlString: wsUrl, protocols: protos, headers: headers, proxySpec: proxySpec) { ev in
                            self.emitKernelEvent(ev)
                        }
                        self.reply(id, ok: true, data: ["ok": true, "socketId": sid])
                    } catch {
                        self.reply(id, ok: false, error: error.localizedDescription)
                    }
                }

            case "net.ws.send":
                guard hasPerm("net") else { return reply(id, ok: false, error: "Permission net denied") }
                let sid = params["socketId"] as? String ?? ""
                let text = params["data"] as? String
                let b64 = params["base64"] as? String
                let isBin = params["isBinary"] as? Bool ?? false
                Task { @MainActor in
                    do {
                        try await self.wsManager.send(socketId: sid, text: text, base64: b64, isBinary: isBin)
                        self.reply(id, ok: true, data: ["ok": true])
                    } catch {
                        self.reply(id, ok: false, error: error.localizedDescription)
                    }
                }

            case "net.ws.close":
                guard hasPerm("net") else { return reply(id, ok: false, error: "Permission net denied") }
                let sid = params["socketId"] as? String ?? ""
                let code = params["code"] as? Int ?? 1000
                let reason = params["reason"] as? String ?? ""
                wsManager.close(socketId: sid, code: code, reason: reason)
                reply(id, ok: true, data: ["ok": true])

            case "kernel.system.ocr":
                guard requireKernelPerm("kernel.system", id: id) else { return }
                let b64 = params["base64"] as? String
                let dUrl = params["dataUrl"] as? String
                Task {
                    let res = await PluginOcrEngine.recognize(base64: b64, dataUrl: dUrl)
                    self.reply(id, ok: true, data: res)
                }

            case "kernel.fs.authorizeDirectory":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                let alias = params["alias"] as? String
                let mode = params["mode"] as? String ?? "readwrite"
                Task { @MainActor in
                    let res = await PluginFsMountStore.shared.authorizeDirectory(pluginId: self.plugin.id, profileId: self.profile.id, alias: alias, mode: mode)
                    self.reply(id, ok: true, data: res)
                }

            case "kernel.fs.listMounts":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                Task { @MainActor in
                    let list = PluginFsMountStore.shared.listMounts(pluginId: self.plugin.id, profileId: self.profile.id)
                    self.reply(id, ok: true, data: list)
                }

            case "kernel.fs.revokeMount":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                let mid = params["mountId"] as? String ?? ""
                Task { @MainActor in
                    let ok = PluginFsMountStore.shared.revokeMount(pluginId: self.plugin.id, profileId: self.profile.id, mountId: mid)
                    self.reply(id, ok: true, data: ["ok": ok])
                }

            case "kernel.fs.readFile":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                let mid = params["mountId"] as? String ?? ""
                let rel = params["relPath"] as? String ?? ""
                Task { @MainActor in
                    do {
                        let out = try PluginFsMountStore.shared.withAuthorizedURL(pluginId: self.plugin.id, profileId: self.profile.id, mountId: mid, relPath: rel) { _, target in
                            let data = try Data(contentsOf: target)
                            return ["text": String(data: data, encoding: .utf8) ?? "", "base64": data.base64EncodedString(), "size": data.count] as [String: Any]
                        }
                        self.reply(id, ok: true, data: out)
                    } catch {
                        self.reply(id, ok: false, error: error.localizedDescription)
                    }
                }

            case "kernel.fs.writeFile":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                let mid = params["mountId"] as? String ?? ""
                let rel = params["relPath"] as? String ?? ""
                let text = params["text"] as? String
                let b64 = params["base64"] as? String
                Task { @MainActor in
                    do {
                        let bytes = try PluginFsMountStore.shared.withAuthorizedURL(pluginId: self.plugin.id, profileId: self.profile.id, mountId: mid, relPath: rel, requireWrite: true) { _, target in
                            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                            let data = b64.flatMap { Data(base64Encoded: $0) } ?? Data((text ?? "").utf8)
                            try data.write(to: target, options: .atomic)
                            return data.count
                        }
                        self.reply(id, ok: true, data: ["ok": true, "bytesWritten": bytes])
                    } catch {
                        self.reply(id, ok: false, error: error.localizedDescription)
                    }
                }

            case "kernel.fs.readDir":
                guard requireKernelPerm("kernel.fs", id: id) else { return }
                let mid = params["mountId"] as? String ?? ""
                let rel = params["relPath"] as? String ?? ""
                Task { @MainActor in
                    do {
                        let entries = try PluginFsMountStore.shared.withAuthorizedURL(pluginId: self.plugin.id, profileId: self.profile.id, mountId: mid, relPath: rel) { _, target in
                            let urls = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: [.isDirectoryKey])
                            return urls.map { u -> [String: Any] in
                                let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                                return ["name": u.lastPathComponent, "isDirectory": isDir, "isFile": !isDir]
                            }
                        }
                        self.reply(id, ok: true, data: entries)
                    } catch {
                        self.reply(id, ok: false, error: error.localizedDescription)
                    }
                }

            case "bus.listServices":
                guard hasPerm("bus") else { return reply(id, ok: false, error: "Permission bus denied") }
                reply(id, ok: true, data: PluginServiceBus.shared.listServices(profileId: profile.id))

            case "bus.registerService":
                guard hasPerm("bus") else { return reply(id, ok: false, error: "Permission bus denied") }
                let svc = params["service"] as? String ?? ""
                let methods = params["methods"] as? [String] ?? []
                reply(id, ok: true, data: PluginServiceBus.shared.registerService(profileId: profile.id, pluginId: plugin.id, service: svc, methods: methods))

            case "host.crypto.hash":
                guard hasPerm("host") else { return reply(id, ok: false, error: "Permission host denied") }
                reply(id, ok: true, data: PluginHostServices.cryptoHash(algorithm: params["algorithm"] as? String ?? "sha256", data: params["data"] as? String ?? ""))

            case "host.crypto.hmac":
                guard hasPerm("host") else { return reply(id, ok: false, error: "Permission host denied") }
                reply(id, ok: true, data: PluginHostServices.cryptoHmac(algorithm: params["algorithm"] as? String ?? "sha256", key: params["key"] as? String ?? "", data: params["data"] as? String ?? ""))

            case "host.crypto.randomBytes":
                guard hasPerm("host") else { return reply(id, ok: false, error: "Permission host denied") }
                reply(id, ok: true, data: PluginHostServices.cryptoRandomBytes(length: params["length"] as? Int ?? 32))

            case "host.translate":
                guard hasPerm("host") else { return reply(id, ok: false, error: "Permission host denied") }
                let tl = params["targetLang"] as? String ?? "zh-CN"
                let texts: [String] = (params["text"] as? [String]) ?? [params["text"] as? String ?? ""]
                Task {
                    let res = await PluginHostServices.translate(texts, targetLang: tl)
                    self.reply(id, ok: res.ok, data: ["ok": res.ok, "texts": res.texts])
                }

            case "kernel.vault.setSecret":
                guard requireKernelPerm("kernel.vault", id: id) else { return }
                let ok = PluginHardwareVault.shared.setSecret(
                    profileId: profile.id,
                    pluginId: plugin.id,
                    key: params["key"] as? String ?? "",
                    value: params["value"] as? String ?? "",
                    requireBiometric: (params["requireBiometric"] as? Bool) == true
                )
                reply(id, ok: ok, data: ["ok": ok])

            case "kernel.vault.getSecret":
                guard requireKernelPerm("kernel.vault", id: id) else { return }
                let vkey = params["key"] as? String ?? ""
                let reason = params["reason"] as? String
                Task {
                    let res = await PluginHardwareVault.shared.getSecret(profileId: self.profile.id, pluginId: self.plugin.id, key: vkey, reason: reason)
                    if let err = res.error {
                        self.reply(id, ok: false, error: err)
                    } else {
                        self.reply(id, ok: true, data: ["found": res.found, "value": res.value as Any])
                    }
                }

            case "kernel.vault.deleteSecret":
                guard requireKernelPerm("kernel.vault", id: id) else { return }
                let deleted = PluginHardwareVault.shared.deleteSecret(profileId: profile.id, pluginId: plugin.id, key: params["key"] as? String ?? "")
                reply(id, ok: true, data: ["deleted": deleted])

            case "kernel.protocol.register":
                guard requireKernelPerm("kernel.protocol", id: id) else { return }
                let pfx = params["prefix"] as? String ?? "assets"
                let files = params["files"] as? [String: [String: Any]] ?? [:]
                let baseUrl = PluginVirtualProtocolHandler.shared.register(pluginId: plugin.id, prefix: pfx, files: files)
                reply(id, ok: true, data: ["ok": true, "prefix": pfx, "baseUrl": baseUrl])

            case "kernel.protocol.unregister":
                guard requireKernelPerm("kernel.protocol", id: id) else { return }
                PluginVirtualProtocolHandler.shared.unregister(pluginId: plugin.id, prefix: params["prefix"] as? String)
                reply(id, ok: true, data: ["removed": true])

            default:
                reply(id, ok: false, error: "Unsupported method on iOS: \(method)")
            }
        }

        private func handleNetRequest(id: String, params: [String: Any]) {
            let rawUrl = params["url"] as? String ?? ""
            guard let url = URL(string: rawUrl), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return reply(id, ok: false, error: "Invalid URL")
            }
            var req = URLRequest(url: url)
            req.httpMethod = (params["method"] as? String ?? "GET").uppercased()
            let timeoutSec = min(120.0, max(1.0, ((params["timeout"] as? Double) ?? 30000.0) / 1000.0))
            req.timeoutInterval = timeoutSec

            if let headers = params["headers"] as? [String: String] {
                for (k, v) in headers where k.lowercased() != "content-length" && k.lowercased() != "host" {
                    req.setValue(v, forHTTPHeaderField: k)
                }
            }
            if let unsafeHeaders = params["unsafeHeaders"] as? [String: String], !unsafeHeaders.isEmpty {
                guard hasPerm("kernel.sniff") && plugin.kernelGranted == true else {
                    return reply(id, ok: false, error: "Kernel permission kernel.sniff requires explicit user authorization", code: "ERR_KERNEL_PERMISSION_LOCKED")
                }
                for (k, v) in unsafeHeaders {
                    req.setValue(v, forHTTPHeaderField: k)
                }
            }

            var activeSession = ProfileNetworkSessions.shared.session(for: profile)
            var usesOneOffProxySession = false
            if let proxyRule = (params["proxy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !proxyRule.isEmpty {
                guard hasPerm("kernel.session") && plugin.kernelGranted == true else {
                    return reply(id, ok: false, error: "Kernel permission kernel.session requires explicit user authorization", code: "ERR_KERNEL_PERMISSION_LOCKED")
                }
                if #available(iOS 17.0, *),
                   let pUrl = URL(string: proxyRule),
                   let host = pUrl.host,
                   let port = pUrl.port,
                   let rawPort = UInt16(exactly: port),
                   let nwPort = NWEndpoint.Port(rawValue: rawPort) {
                    let cfg = URLSessionConfiguration.ephemeral
                    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
                    if pUrl.scheme?.lowercased().hasPrefix("socks") == true {
                        cfg.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
                    } else {
                        cfg.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)]
                    }
                    activeSession = URLSession(configuration: cfg)
                    usesOneOffProxySession = true
                }
            }

            if let multipart = params["multipart"] as? [[String: Any]] {
                let boundary = "----PrismFormBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                var bodyData = Data()
                for field in multipart {
                    guard let name = field["name"] as? String else { continue }
                    if let b64 = field["base64"] as? String, let fileData = Data(base64Encoded: b64) {
                        let fname = (field["filename"] as? String) ?? "blob"
                        let ctype = (field["contentType"] as? String) ?? "application/octet-stream"
                        bodyData.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(fname)\"\r\nContent-Type: \(ctype)\r\n\r\n".utf8))
                        bodyData.append(fileData)
                        bodyData.append(Data("\r\n".utf8))
                    } else {
                        let val = (field["value"] as? String) ?? ""
                        bodyData.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(val)\r\n".utf8))
                    }
                }
                bodyData.append(Data("--\(boundary)--\r\n".utf8))
                req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                req.httpBody = bodyData
            } else if let b64 = params["bodyBase64"] as? String, let bin = Data(base64Encoded: b64) {
                req.httpBody = bin
            } else if let dataStr = params["data"] as? String, req.httpMethod != "GET", req.httpMethod != "HEAD" {
                req.httpBody = dataStr.data(using: .utf8)
            }

            let rt = (params["responseType"] as? String ?? "").lowercased()
            let requestId = (params["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let task = activeSession.dataTask(with: req) { data, response, err in
                if !requestId.isEmpty {
                    DispatchQueue.main.async { self.activeNetTasks.removeValue(forKey: requestId) }
                }
                if let err {
                    return self.reply(id, ok: false, error: err.localizedDescription)
                }
                let http = response as? HTTPURLResponse
                var headerMap: [String: String] = [:]
                var rawLines: [String] = []
                if let fields = http?.allHeaderFields {
                    for (k, v) in fields {
                        let ks = "\(k)"
                        let vs = "\(v)"
                        headerMap[ks.lowercased()] = vs
                        rawLines.append("\(ks): \(vs)")
                    }
                }
                let bodyBytes = data ?? Data()
                var out: [String: Any] = [
                    "status": http?.statusCode ?? 0,
                    "statusText": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 200),
                    "finalUrl": response?.url?.absoluteString ?? rawUrl,
                    "headers": headerMap,
                    "responseHeaders": rawLines.joined(separator: "\r\n"),
                ]
                if rt == "arraybuffer" || rt == "blob" {
                    out["responseText"] = ""
                    out["base64Body"] = bodyBytes.base64EncodedString()
                } else {
                    out["responseText"] = String(data: bodyBytes, encoding: .utf8) ?? ""
                }
                self.reply(id, ok: true, data: out)
            }
            if !requestId.isEmpty { activeNetTasks[requestId] = task }
            task.resume()
            if usesOneOffProxySession {
                // One-off proxy sessions are never reused; release them once the task ends.
                activeSession.finishTasksAndInvalidate()
            }
        }
    }

    private static var prismUiLiquidGlassCss: String {
        PluginPageRuntimeSource.liquidGlassCss
    }

    private static var prismUiEngineScript: String {
        "(function () { 'use strict'; if (window.prismUI) return; window.prismUI = (\(PluginPageRuntimeSource.prismUiFactoryScript))({ plugin: window.prismPlugin }); })();"
    }
}
