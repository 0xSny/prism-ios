import Foundation
import UniformTypeIdentifiers
import UIKit

/// Minimal mirror of the host app's `SharedPluginItem` (the extension does not link app sources).
private struct ShareItem: Codable {
    var kind: String
    var text: String?
    var url: String?
}

/// Share sheet → Prism. The payload travels inside the `prism://share?d=…` URL itself, so it
/// works for re-signed / sideloaded builds that have no App Group entitlement.
final class ShareViewController: UIViewController {
    private static let maxTextLength = 8_000
    private static let maxItems = 8
    private var didRun = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didRun else { return }
        didRun = true
        collectAndForward()
    }

    private func collectAndForward() {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish()
            return
        }
        let lock = NSLock()
        var collected: [ShareItem] = []
        let group = DispatchGroup()
        let append: (ShareItem) -> Void = { item in
            lock.lock()
            if collected.count < Self.maxItems { collected.append(item) }
            lock.unlock()
        }

        for item in extensionItems {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier) { val, _ in
                        if let url = val as? URL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                            append(ShareItem(kind: "url", url: url.absoluteString))
                        }
                        group.leave()
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { val, _ in
                        var text: String?
                        if let s = val as? String { text = s }
                        else if let d = val as? Data { text = String(data: d, encoding: .utf8) }
                        if let text, !text.isEmpty {
                            append(ShareItem(kind: "text", text: String(text.prefix(Self.maxTextLength))))
                        }
                        group.leave()
                    }
                }
            }
        }

        group.notify(queue: .main) {
            if !collected.isEmpty, let url = Self.makeHostURL(collected) {
                self.openHostURL(url)
            }
            self.finish()
        }
    }

    private static func makeHostURL(_ items: [ShareItem]) -> URL? {
        guard let data = try? JSONEncoder().encode(items) else { return nil }
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var comps = URLComponents()
        comps.scheme = "prism"
        comps.host = "share"
        comps.queryItems = [URLQueryItem(name: "d", value: b64)]
        return comps.url
    }

    /// Extensions may not call `UIApplication.shared` / `open(_:options:)` at compile time
    /// (APPLICATION_EXTENSION_API_ONLY). Walk the responder chain to the host application and
    /// invoke `openURL:options:completionHandler:` at runtime (the 1-arg `openURL:` is a no-op on iOS 18+).
    private func openHostURL(_ url: URL) {
        typealias OpenURLFn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
        let sel = NSSelectorFromString("openURL:options:completionHandler:")
        guard let appClass = NSClassFromString("UIApplication") else { return }
        var responder: UIResponder? = self
        while let r = responder {
            if r.isKind(of: appClass), r.responds(to: sel) {
                let imp = r.method(for: sel)
                let fn = unsafeBitCast(imp, to: OpenURLFn.self)
                fn(r, sel, url as NSURL, NSDictionary(), nil)
                return
            }
            responder = r.next
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
