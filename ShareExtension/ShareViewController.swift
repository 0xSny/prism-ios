import Foundation
import UniformTypeIdentifiers
import UIKit

final class ShareViewController: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        collectAndForward()
    }

    private func collectAndForward() {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish()
            return
        }
        var collected: [SharedPluginItem] = []
        let group = DispatchGroup()

        for item in extensionItems {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier) { val, _ in
                        if let url = val as? URL {
                            collected.append(SharedPluginItem(kind: "url", url: url.absoluteString))
                        }
                        group.leave()
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { val, _ in
                        if let text = val as? String {
                            collected.append(SharedPluginItem(kind: "text", text: text))
                        }
                        group.leave()
                    }
                }
            }
        }

        group.notify(queue: .main) {
            if !collected.isEmpty {
                PluginShareQueueStore.enqueue(collected)
                if let url = URL(string: "prism://plugin/share") {
                    self.openHostURL(url)
                }
            }
            self.finish()
        }
    }

    private func openHostURL(_ url: URL) {
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                break
            }
            responder = r.next
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
