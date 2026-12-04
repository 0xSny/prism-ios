import Foundation
import UIKit
import WebKit

@MainActor
enum PageExportService {
    static func exportPDF(from webView: WKWebView, title: String) async throws -> URL {
        let pdfData = try await webView.pdf(configuration: WKPDFConfiguration())
        let stem = sanitizeFileStem(title.isEmpty ? (webView.url?.host ?? "webpage") : title)
        let stamp = Int(Date().timeIntervalSince1970)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(stem)-\(stamp).pdf")
        try pdfData.write(to: fileURL, options: .atomic)
        return fileURL
    }

    static func captureFullPageScreenshot(from webView: WKWebView) async -> UIImage? {
        let scrollView = webView.scrollView
        let bounds = webView.bounds
        guard bounds.width > 10, bounds.height > 10 else { return nil }

        let contentSize = scrollView.contentSize
        let totalWidth = bounds.width
        let maxCapHeight: CGFloat = 14_000
        let totalHeight = min(max(contentSize.height, bounds.height), maxCapHeight)
        let pageHeight = bounds.height

        let originalOffset = scrollView.contentOffset
        let originalShowsVertical = scrollView.showsVerticalScrollIndicator
        scrollView.showsVerticalScrollIndicator = false
        defer {
            scrollView.setContentOffset(originalOffset, animated: false)
            scrollView.showsVerticalScrollIndicator = originalShowsVertical
        }

        var tiles: [(y: CGFloat, rectHeight: CGFloat, image: UIImage)] = []
        var offsetY: CGFloat = 0

        while offsetY < totalHeight - 0.5 {
            let maxOffsetY = max(0, totalHeight - pageHeight)
            let clampedY = min(offsetY, maxOffsetY)
            scrollView.setContentOffset(CGPoint(x: originalOffset.x, y: clampedY), animated: false)
            try? await Task.sleep(nanoseconds: 110_000_000)

            let remaining = totalHeight - offsetY
            let sliceHeight = min(pageHeight, remaining)
            let snapOffsetInView = offsetY - clampedY

            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            cfg.rect = CGRect(x: 0, y: snapOffsetInView, width: totalWidth, height: sliceHeight)

            guard let tileImage = await takeSnapshotAsync(webView: webView, configuration: cfg) else {
                break
            }
            tiles.append((y: offsetY, rectHeight: sliceHeight, image: tileImage))
            offsetY += sliceHeight
        }

        guard !tiles.isEmpty else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = min(UIScreen.main.scale, 2.0)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: totalWidth, height: totalHeight), format: format)
        return renderer.image { _ in
            for tile in tiles {
                tile.image.draw(in: CGRect(x: 0, y: tile.y, width: totalWidth, height: tile.rectHeight))
            }
        }
    }

    private static func takeSnapshotAsync(webView: WKWebView, configuration: WKSnapshotConfiguration) async -> UIImage? {
        await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private static func sanitizeFileStem(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = String(cleaned.prefix(48))
        return prefix.isEmpty ? "prism-page" : prefix
    }
}
