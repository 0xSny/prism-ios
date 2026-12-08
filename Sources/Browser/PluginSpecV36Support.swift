import Foundation
import UIKit
import WebKit

// MARK: - Spec v3.6 Static Linter Gate

struct PrismPluginLintIssue: Sendable {
    let rule: String
    let line: Int
    let column: Int
    let snippet: String
    let message: String
    let fix: String
}

enum PrismPluginStaticLinter {
    static func isSpecV36OrLater(_ specVersion: String?) -> Bool {
        guard let raw = specVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let parts = raw.split(separator: ".")
        let major = Int(parts.first ?? "") ?? 0
        let minor = Int(parts.dropFirst().first ?? "0") ?? 0
        return major > 3 || (major == 3 && minor >= 6)
    }

    static func isBroadWildcardPattern(_ pattern: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if trimmed == "*" || trimmed == "<all_urls>" { return true }
        return trimmed.range(of: #"^(?:https?|\*)://\*(?:/.*)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func stripHtmlCommentsPreserveLines(_ html: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"<!--[\s\S]*?-->"#) else { return html }
        let ns = html as NSString
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return html }
        let mutable = NSMutableString(string: html)
        for m in matches.reversed() {
            let sub = ns.substring(with: m.range)
            let replaced = String(sub.map { $0 == "\n" ? "\n" : " " })
            mutable.replaceCharacters(in: m.range, with: replaced)
        }
        return mutable as String
    }

    static func stripJsCommentsPreserveLines(_ code: String) -> String {
        let chars = Array(code)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        enum State { case code, sq, dq, tpl, slc, mlc }
        var state: State = .code
        while i < chars.count {
            let ch = chars[i]
            let next: Character = (i + 1 < chars.count) ? chars[i + 1] : "\0"
            switch state {
            case .slc:
                if ch == "\n" { out.append("\n"); state = .code } else { out.append(" ") }
                i += 1
            case .mlc:
                if ch == "*" && next == "/" {
                    out.append(" "); out.append(" "); i += 2; state = .code
                } else {
                    out.append(ch == "\n" ? "\n" : " "); i += 1
                }
            case .sq, .dq:
                out.append(ch)
                if ch == "\\" && i + 1 < chars.count {
                    out.append(chars[i + 1]); i += 2
                } else {
                    if (state == .sq && ch == "'") || (state == .dq && ch == "\"") { state = .code }
                    i += 1
                }
            case .tpl:
                out.append(ch)
                if ch == "\\" && i + 1 < chars.count {
                    out.append(chars[i + 1]); i += 2
                } else {
                    if ch == "`" { state = .code }
                    i += 1
                }
            case .code:
                if ch == "/" && next == "/" {
                    out.append(" "); out.append(" "); i += 2; state = .slc
                } else if ch == "/" && next == "*" {
                    out.append(" "); out.append(" "); i += 2; state = .mlc
                } else if ch == "'" {
                    out.append(ch); state = .sq; i += 1
                } else if ch == "\"" {
                    out.append(ch); state = .dq; i += 1
                } else if ch == "`" {
                    out.append(ch); state = .tpl; i += 1
                } else {
                    out.append(ch); i += 1
                }
            }
        }
        return String(out)
    }

    private static func lineCol(in text: String, utf16Offset: Int) -> (line: Int, col: Int) {
        let prefix = (text as NSString).substring(to: min(utf16Offset, (text as NSString).length))
        let lines = prefix.components(separatedBy: "\n")
        return (lines.count, (lines.last?.count ?? 0) + 1)
    }

    static func lint(_ rawHtml: String, specVersion: String?, enforceAllVersions: Bool = false) -> [PrismPluginLintIssue] {
        let htmlNoComments = stripHtmlCommentsPreserveLines(rawHtml)
        let rawLines = rawHtml.components(separatedBy: "\n")
        let strict = enforceAllVersions || isSpecV36OrLater(specVersion)
        if !strict { return [] }

        var issues: [PrismPluginLintIssue] = []
        func addIssue(_ rule: String, _ line: Int, _ col: Int, _ msg: String, _ fix: String) {
            let snip = (line >= 1 && line <= rawLines.count) ? rawLines[line - 1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            issues.append(PrismPluginLintIssue(rule: rule, line: line, column: col, snippet: String(snip.prefix(140)), message: msg, fix: fix))
        }

        if let styleRe = try? NSRegularExpression(pattern: #"<style\b[^>]*>"#, options: [.caseInsensitive]) {
            let ns = htmlNoComments as NSString
            for m in styleRe.matches(in: htmlNoComments, range: NSRange(location: 0, length: ns.length)) {
                let lc = lineCol(in: htmlNoComments, utf16Offset: m.range.location)
                addIssue("no-style-tag", lc.line, lc.col, "禁止手写 <style> 标签或直接注入样式", "改用 prismUI 内置液态玻璃组件或 prismPage.layoutRules(...)")
            }
        }

        if let scriptRe = try? NSRegularExpression(pattern: #"<script\b([^>]*)>([\s\S]*?)</script>"#, options: [.caseInsensitive]) {
            let ns = htmlNoComments as NSString
            for m in scriptRe.matches(in: htmlNoComments, range: NSRange(location: 0, length: ns.length)) {
                let attrs = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
                let body = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
                if attrs.range(of: #"type\s*=\s*["']application/prism-manifest\+json["']"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    continue
                }
                let isCS = attrs.range(of: #"type\s*=\s*["']application/prism-content-script["']"#, options: [.regularExpression, .caseInsensitive]) != nil
                if isCS {
                    let isMain = attrs.range(of: #"data-world\s*=\s*["']main["']"#, options: [.regularExpression, .caseInsensitive]) != nil
                    if isMain {
                        var matches: [String] = []
                        if let mre = try? NSRegularExpression(pattern: #"data-matches\s*=\s*["']([^"']*)["']"#, options: [.caseInsensitive]),
                           let mm = mre.firstMatch(in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length)),
                           mm.range(at: 1).location != NSNotFound {
                            matches = (attrs as NSString).substring(with: mm.range(at: 1))
                                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        }
                        if matches.isEmpty || matches.contains(where: { isBroadWildcardPattern($0) }) {
                            let lc = lineCol(in: htmlNoComments, utf16Offset: m.range.location)
                            addIssue("no-broad-main-world", lc.line, lc.col, "禁止 data-world=\"main\" 配合泛域名匹配", "请改用默认 data-world=\"isolated\" 配合 prismPage.execInMain(...)")
                        }
                    }
                }

                let openEnd = ns.range(of: ">", range: m.range).location + 1
                let baseLc = lineCol(in: htmlNoComments, utf16Offset: openEnd)
                let bodyStripped = stripJsCommentsPreserveLines(body)
                let bns = bodyStripped as NSString

                func scan(_ pat: String, _ rule: String, _ msg: String, _ fix: String) {
                    guard let re = try? NSRegularExpression(pattern: pat) else { return }
                    for hit in re.matches(in: bodyStripped, range: NSRange(location: 0, length: bns.length)) {
                        let rel = lineCol(in: bodyStripped, utf16Offset: hit.range.location)
                        let absLine = baseLc.line + rel.line - 1
                        let absCol = rel.line == 1 ? baseLc.col + rel.col - 1 : rel.col
                        addIssue(rule, absLine, absCol, msg, fix)
                    }
                }

                scan(#"\bdocument\s*\.\s*createElement(?:NS)?\s*\("#, "no-create-element", "禁止直接调用 document.createElement / createElementNS", "改用 prismUI.* 与 prismPage.*")
                scan(#"(?:\.\s*(?:innerHTML|outerHTML)\b|\.\s*insertAdjacentHTML\s*\(|\bdocument\s*\.\s*write(?:ln)?\s*\()"#, "no-unsafe-html", "禁止使用 innerHTML / outerHTML / insertAdjacentHTML / document.write", "改用 prismUI 或 prismUI.sanitizedHtml(...)")
                scan(#"(?:\b(?:window|globalThis|self)\s*\.\s*(?:prompt|alert|confirm)|(?<![.\w$])(?:prompt|alert|confirm))\s*\("#, "no-blocking-dialog", "禁止调用原生阻塞弹窗 window.prompt / alert / confirm", "改用 prismUI.confirm / prismPage.modal.prompt")
                if isCS {
                    scan(#"\b(?:window|globalThis|self)\s*(?:\.\s*(?:prismBridge|prismPlugin|prismUI|prismPage|__[A-Za-z0-9_$]*)|\[\s*['"](?:prismBridge|prismPlugin|prismUI|prismPage|__[^'"]*)['"]\s*\])"#, "no-window-leak-in-cs", "禁止在 prism-content-script 中读写 window.prismBridge / window.__*", "改用闭包注入参数 { prismUI, prismPage, prismBridge } 与闭包 Symbol()")
                }
            }
        }
        return issues.sorted { $0.line < $1.line }
    }

    static func assertPasses(_ rawHtml: String, specVersion: String?, enforceAllVersions: Bool = false) throws {
        let issues = lint(rawHtml, specVersion: specVersion, enforceAllVersions: enforceAllVersions)
        guard issues.isEmpty else {
            let lines = issues.map { "Line \($0.line):\($0.column) [\($0.rule)] \($0.message) -> \($0.fix)" }.joined(separator: "\n")
            throw NSError(domain: "PrismStaticGate", code: 400, userInfo: [NSLocalizedDescriptionKey: "[Prism Static Gate] 拦截拒载:\n\(lines)"])
        }
    }
}

// MARK: - Spec v3.6 Native Mobile Safari UA Alignment

enum NativeSafariUserAgentHelper {
    static func mobileSafariApplicationName() -> String {
        let ver = UIDevice.current.systemVersion.split(separator: ".")
        let major = ver.first.map(String.init) ?? "18"
        let minor = ver.dropFirst().first.map(String.init) ?? "0"
        return "Version/\(major).\(minor) Mobile/15E148 Safari/604.1"
    }

    static func desktopSafariUserAgent() -> String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    }
}

// MARK: - Spec v3.6 Closed Shadow DOM + prismPage Runtime

enum PluginPageRuntimeSource {
    static let liquidGlassCss: String = #"""

:root, :host, .pui-shadow-root {
  color-scheme: light;
  --prism-bg: linear-gradient(145deg, #f3f7ff 0%, #eef3fb 55%, #f6f9ff 100%);
  --prism-surface: rgba(255, 255, 255, 0.82);
  --prism-surface-2: rgba(241, 245, 252, 0.76);
  --prism-glass-bg: rgba(255, 255, 255, 0.78);
  --prism-glass-border: rgba(15, 23, 42, 0.10);
  --prism-glass-highlight: rgba(255, 255, 255, 0.88);
  --prism-shadow-sm: 0 4px 18px rgba(15, 23, 42, 0.06), inset 0 1px 0 var(--prism-glass-highlight);
  --prism-shadow-lg: 0 16px 42px rgba(15, 23, 42, 0.16), inset 0 1px 0 var(--prism-glass-highlight);
  --prism-border: rgba(15, 23, 42, 0.12);
  --prism-text: #0f172a;
  --prism-text-muted: #64748b;
  --prism-accent: #4f46e5;
  --prism-accent-soft: rgba(79, 70, 229, 0.12);
  --prism-danger: #ef4444;
  --prism-success: #10b981;
  --prism-warn: #f59e0b;
}
html[data-prism-theme="dark"], :host([data-prism-theme="dark"]), .pui-shadow-root[data-prism-theme="dark"] {
  color-scheme: dark;
  --prism-bg: linear-gradient(145deg, #13161d 0%, #171b24 55%, #12151c 100%);
  --prism-surface: rgba(34, 38, 48, 0.84);
  --prism-surface-2: rgba(45, 50, 62, 0.74);
  --prism-glass-bg: rgba(24, 28, 36, 0.80);
  --prism-glass-border: rgba(255, 255, 255, 0.12);
  --prism-glass-highlight: rgba(255, 255, 255, 0.09);
  --prism-shadow-sm: 0 6px 22px rgba(0, 0, 0, 0.30), inset 0 1px 0 var(--prism-glass-highlight);
  --prism-shadow-lg: 0 18px 46px rgba(0, 0, 0, 0.50), inset 0 1px 0 var(--prism-glass-highlight);
  --prism-border: rgba(255, 255, 255, 0.12);
  --prism-text: #f1f5f9;
  --prism-text-muted: #94a3b8;
  --prism-accent-soft: rgba(129, 140, 248, 0.16);
}
.pui-shadow-root {
  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  font-size: 13px;
  line-height: 1.48;
  color: var(--prism-text);
  -webkit-font-smoothing: antialiased;
  box-sizing: border-box;
}
.pui-shadow-root *, .pui-shadow-root *::before, .pui-shadow-root *::after {
  box-sizing: border-box;
}
html, body {
  margin: 0; padding: 0; min-height: 100%;
  background: var(--prism-bg);
  color: var(--prism-text);
  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  font-size: 13px; line-height: 1.48;
  -webkit-font-smoothing: antialiased;
}
*::-webkit-scrollbar { width: 6px; height: 6px; }
*::-webkit-scrollbar-track { background: transparent; }
*::-webkit-scrollbar-thumb { background: rgba(100, 116, 139, 0.28); border-radius: 999px; }
*::-webkit-scrollbar-thumb:hover { background: rgba(100, 116, 139, 0.48); }
.prism-app {
  padding: 12px;
  padding-bottom: calc(16px + env(safe-area-inset-bottom, 0px));
  display: flex; flex-direction: column; gap: 10px; box-sizing: border-box;
}
.prism-card, .pui-glass {
  background: var(--prism-glass-bg);
  backdrop-filter: blur(18px) saturate(185%);
  -webkit-backdrop-filter: blur(18px) saturate(185%);
  border: 1px solid var(--prism-glass-border);
  box-shadow: var(--prism-shadow-sm);
  border-radius: 13px; padding: 11px;
}
.prism-row { display: flex; align-items: center; gap: 8px; }
.prism-muted { color: var(--prism-text-muted); font-size: 12px; }
.prism-btn {
  min-height: 32px; padding: 0 12px; border-radius: 9px;
  border: 1px solid var(--prism-border);
  background: var(--prism-surface-2); color: var(--prism-text);
  font-size: 12px; font-weight: 600; cursor: pointer; white-space: nowrap;
  display: inline-flex; align-items: center; justify-content: center; gap: 5px;
  touch-action: manipulation;
  transition: transform .18s cubic-bezier(0.22, 1, 0.36, 1), filter .16s ease, background .16s ease, box-shadow .18s ease;
}
.prism-btn:hover:not(:disabled) { transform: translateY(-1px); filter: brightness(1.04); box-shadow: 0 3px 10px rgba(15, 23, 42, 0.08); }
.prism-btn:active:not(:disabled) { transform: scale(0.97); }
.prism-btn:disabled { opacity: 0.46; cursor: not-allowed; filter: grayscale(0.35); }
.prism-btn.is-loading { pointer-events: none; opacity: 0.80; }
.prism-btn.is-loading::before {
  content: ""; width: 11px; height: 11px; border-radius: 50%;
  border: 2px solid currentColor; border-top-color: transparent;
  animation: puiSpin .65s linear infinite; flex-shrink: 0;
}
@keyframes puiSpin { to { transform: rotate(360deg); } }
@keyframes puiFadeSlide { from { opacity: 0; transform: translateY(-4px) scale(0.98); } to { opacity: 1; transform: translateY(0) scale(1); } }
.prism-btn-primary { background: var(--prism-accent); border-color: transparent; color: #fff; }
.prism-btn-ghost { background: transparent; }
.prism-btn-danger { background: rgba(239,68,68,0.14); border-color: rgba(239,68,68,0.32); color: var(--prism-danger); }
.prism-btn-sm { min-height: 26px; padding: 0 9px; font-size: 11px; border-radius: 7px; }
.pui-field { display: flex; flex-direction: column; gap: 4px; min-width: 0; }
.pui-field-label { font-size: 11.5px; font-weight: 600; color: var(--prism-text); }
.pui-field-hint { font-size: 11px; color: var(--prism-text-muted); }
.pui-input-wrap { position: relative; display: flex; align-items: center; width: 100%; }
.pui-clear-btn {
  position: absolute; right: 6px; width: 18px; height: 18px; border-radius: 50%;
  border: none; background: rgba(100,116,139,0.20); color: var(--prism-text);
  font-size: 11px; line-height: 1; cursor: pointer; display: inline-flex; align-items: center; justify-content: center;
}
.pui-clear-btn:hover { background: rgba(100,116,139,0.36); }
.prism-input, .prism-textarea, .prism-select, .pui-select-trigger {
  width: 100%; box-sizing: border-box; border-radius: 9px;
  border: 1px solid var(--prism-border);
  background: var(--prism-surface); color: var(--prism-text);
  font-size: 12.5px; padding: 6px 10px; outline: none;
  transition: border-color .16s ease, box-shadow .16s ease;
}
.prism-input.has-clear { padding-right: 28px; }
.prism-input, .prism-select, .pui-select-trigger { min-height: 32px; }
.prism-textarea { min-height: 78px; resize: vertical; font-family: inherit; }
.prism-input:focus, .prism-textarea:focus, .prism-select:focus, .pui-select-trigger:focus {
  border-color: var(--prism-accent); box-shadow: 0 0 0 3px var(--prism-accent-soft);
}
.prism-input:disabled, .prism-textarea:disabled, .prism-select:disabled, .pui-select-trigger:disabled { opacity: 0.48; cursor: not-allowed; }
.pui-select-trigger {
  display: inline-flex; align-items: center; justify-content: space-between; gap: 6px;
  cursor: pointer; text-align: left; font-weight: 500;
}
.pui-menu-portal {
  position: fixed; z-index: 99999; min-width: 140px; max-height: 240px; overflow-y: auto;
  padding: 5px; border-radius: 11px;
  background: var(--prism-glass-bg);
  backdrop-filter: blur(22px) saturate(190%); -webkit-backdrop-filter: blur(22px) saturate(190%);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-lg);
  display: flex; flex-direction: column; gap: 2px;
  animation: puiFadeSlide .16s cubic-bezier(0.22, 1, 0.36, 1);
}
.pui-menu-item {
  width: 100%; border: none; background: transparent; color: var(--prism-text);
  text-align: left; padding: 6px 9px; border-radius: 7px; font-size: 12px; cursor: pointer;
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
}
.pui-menu-item:hover { background: var(--prism-accent-soft); }
.pui-menu-item.is-active { background: var(--prism-accent); color: #fff; font-weight: 600; }
.pui-check {
  appearance: none; -webkit-appearance: none; width: 16px; height: 16px; border-radius: 5px;
  border: 1.5px solid var(--prism-border); background: var(--prism-surface);
  cursor: pointer; display: inline-grid; place-items: center; flex-shrink: 0;
  transition: background .15s ease, border-color .15s ease;
}
.pui-check:checked { background: var(--prism-accent); border-color: var(--prism-accent); }
.pui-check:checked::after { content: ""; width: 4px; height: 8px; border: solid #fff; border-width: 0 2px 2px 0; transform: rotate(45deg) translate(-1px, -1px); }
.prism-dropzone {
  border: 1.5px dashed var(--prism-accent); border-radius: 12px; padding: 14px 10px;
  text-align: center; background: var(--prism-surface-2); cursor: pointer;
  transition: background .16s ease, border-color .16s ease, transform .16s ease;
}
.prism-dropzone.is-dragover { background: var(--prism-accent-soft); border-color: #818cf8; transform: scale(0.99); }
.pui-dropzone-previews { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; justify-content: center; }
.pui-dz-chip {
  display: inline-flex; align-items: center; gap: 6px; padding: 4px 7px; border-radius: 8px;
  background: var(--prism-surface); border: 1px solid var(--prism-border); font-size: 11px;
}
.pui-dz-chip img { width: 24px; height: 24px; border-radius: 4px; object-fit: cover; }
.prism-badge {
  display: inline-flex; align-items: center; padding: 2px 8px; border-radius: 999px;
  font-size: 10.5px; font-weight: 600; background: var(--prism-surface-2);
  color: var(--prism-text-muted); border: 1px solid var(--prism-border); white-space: nowrap;
}
.prism-badge.is-accent { border-color: var(--prism-accent); color: var(--prism-accent); background: var(--prism-accent-soft); }
.prism-badge.is-live, .prism-badge.is-success { border-color: var(--prism-success); color: var(--prism-success); background: rgba(16,185,129,0.14); }
.prism-badge.is-warn { border-color: var(--prism-warn); color: var(--prism-warn); background: rgba(245,158,11,0.14); }
.prism-badge.is-danger { border-color: var(--prism-danger); color: var(--prism-danger); background: rgba(239,68,68,0.14); }
.pui-code-wrap { display: flex; flex-direction: column; gap: 4px; }
.prism-code, .pui-code-pre {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 11px;
  background: var(--prism-surface-2); border: 1px solid var(--prism-border);
  border-radius: 9px; padding: 8px 10px; white-space: pre-wrap; word-break: break-all; margin: 0; overflow: auto;
}
.pui-code-pre.is-nowrap { white-space: pre; word-break: normal; }
.pui-stack { display: flex; flex-direction: column; gap: 8px; min-width: 0; }
.pui-between { display: flex; align-items: center; justify-content: space-between; gap: 6px; flex-wrap: wrap; }
.pui-grid { display: grid; gap: 6px; }
.pui-title { font-size: 13.5px; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pui-status { padding: 7px 10px; border-radius: 9px; font-size: 11.5px; border: 1px solid var(--prism-border); background: var(--prism-surface-2); word-break: break-word; }
.pui-status.is-ok { border-color: var(--prism-success); color: var(--prism-success); }
.pui-status.is-err { border-color: var(--prism-danger); color: var(--prism-danger); }
.pui-prog { width: 100%; height: 4px; border-radius: 999px; background: var(--prism-surface-2); overflow: hidden; margin-top: 5px; }
.pui-prog-bar { height: 100%; background: var(--prism-accent); transition: width .16s ease; }
.pui-filter-tabs { display: flex; flex-wrap: wrap; gap: 4px; padding: 3px; border-radius: 10px; background: var(--prism-surface-2); border: 1px solid var(--prism-border); }
.pui-list { display: flex; flex-direction: column; gap: 6px; overflow-y: auto; padding-right: 2px; }
.pui-item { display: flex; flex-direction: column; gap: 6px; padding: 9px; border-radius: 11px; border: 1px solid var(--prism-glass-border); background: var(--prism-surface); transition: border-color .15s ease; }
.pui-item:hover { border-color: var(--prism-accent); }
.pui-item-top { display: flex; align-items: flex-start; gap: 8px; min-width: 0; }
.pui-thumb { width: 40px; height: 40px; border-radius: 7px; object-fit: cover; border: 1px solid var(--prism-border); flex-shrink: 0; }
.pui-item-title { font-size: 12px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pui-item-sub { font-family: ui-monospace, Menlo, monospace; font-size: 10.5px; color: var(--prism-text-muted); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pui-empty { text-align: center; padding: 18px 10px; color: var(--prism-text-muted); font-size: 12px; display: flex; flex-direction: column; align-items: center; gap: 4px; }
.pui-fold > summary { cursor: pointer; font-size: 12px; font-weight: 600; list-style: none; display: flex; align-items: center; justify-content: space-between; user-select: none; }
.pui-fold[open] > .pui-stack { animation: puiFadeSlide .18s ease; }
.pui-switch { display: flex; align-items: center; justify-content: space-between; gap: 10px; padding: 6px 8px; border-radius: 10px; background: var(--prism-surface); border: 1px solid var(--prism-glass-border); }
.pui-switch-track {
  width: 38px; height: 22px; border-radius: 999px; border: 1px solid var(--prism-border);
  background: var(--prism-surface-2); position: relative; cursor: pointer; padding: 0; flex-shrink: 0;
  transition: background .18s ease, border-color .18s ease;
}
.pui-switch-track.is-on { background: var(--prism-accent); border-color: transparent; }
.pui-switch-track:disabled { opacity: 0.5; cursor: not-allowed; }
.pui-switch-thumb {
  position: absolute; top: 2px; left: 2px; width: 16px; height: 16px; border-radius: 50%;
  background: #fff; box-shadow: 0 1px 4px rgba(0,0,0,0.22);
  transition: transform .18s cubic-bezier(0.22, 1, 0.36, 1);
}
.pui-switch-track.is-on .pui-switch-thumb { transform: translateX(16px); }
.pui-slider { display: flex; flex-direction: column; gap: 5px; }
.pui-slider-range { width: 100%; accent-color: var(--prism-accent); cursor: pointer; }
.pui-slider-val { font-size: 11px; font-weight: 700; color: var(--prism-accent); background: var(--prism-accent-soft); padding: 1px 7px; border-radius: 999px; }
.pui-segmented { display: inline-flex; padding: 3px; border-radius: 10px; background: var(--prism-surface-2); border: 1px solid var(--prism-border); gap: 2px; flex-wrap: wrap; }
.pui-seg-btn { border: none; background: transparent; color: var(--prism-text-muted); padding: 4px 10px; border-radius: 7px; font-size: 11.5px; font-weight: 600; cursor: pointer; transition: all .15s ease; }
.pui-seg-btn.is-active { background: var(--prism-surface); color: var(--prism-text); box-shadow: 0 1px 4px rgba(15,23,42,0.10); }
.pui-modal-backdrop {
  position: fixed; inset: 0; z-index: 99990; background: rgba(15, 23, 42, 0.42);
  backdrop-filter: blur(6px); display: flex; align-items: center; justify-content: center; padding: 14px;
}
.pui-modal {
  width: 100%; max-width: 440px; max-height: 86vh; display: flex; flex-direction: column;
  background: var(--prism-glass-bg); backdrop-filter: blur(22px) saturate(190%);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-lg);
  border-radius: 14px; overflow: hidden; animation: puiFadeSlide .18s cubic-bezier(0.22, 1, 0.36, 1);
}
.pui-modal-header { padding: 11px 14px; border-bottom: 1px solid var(--prism-border); display: flex; align-items: center; justify-content: space-between; font-weight: 700; font-size: 13.5px; }
.pui-modal-body { padding: 12px 14px; overflow-y: auto; display: flex; flex-direction: column; gap: 10px; }
.pui-modal-footer { padding: 10px 14px; border-top: 1px solid var(--prism-border); display: flex; justify-content: flex-end; gap: 8px; }
.pui-table-wrap { width: 100%; overflow: auto; border-radius: 11px; border: 1px solid var(--prism-glass-border); background: var(--prism-surface); }
.pui-table { width: 100%; border-collapse: collapse; font-size: 12px; text-align: left; }
.pui-table th { position: sticky; top: 0; z-index: 2; background: var(--prism-glass-bg); backdrop-filter: blur(12px); padding: 8px 10px; font-weight: 700; border-bottom: 1px solid var(--prism-border); white-space: nowrap; user-select: none; }
.pui-table th.is-sortable { cursor: pointer; }
.pui-table td { padding: 7px 10px; border-bottom: 1px solid var(--prism-glass-border); vertical-align: middle; }
.pui-table tr:last-child td { border-bottom: none; }
.pui-table tbody tr:hover { background: var(--prism-accent-soft); }
.pui-stat-grid { display: grid; gap: 8px; }
.pui-stat-card { padding: 10px 11px; border-radius: 11px; border: 1px solid var(--prism-glass-border); background: var(--prism-surface); display: flex; flex-direction: column; gap: 2px; }
.pui-stat-val { font-size: 18px; font-weight: 800; line-height: 1.2; }
.pui-split-pane { display: grid; grid-template-columns: var(--pui-split-w, 240px) minmax(0, 1fr); gap: 10px; align-items: start; }
.pui-split-side, .pui-split-main { min-width: 0; }
@media (max-width: 640px) { .pui-split-pane { grid-template-columns: 1fr; } }
html[data-prism-surface="popover"] .pui-split-pane { grid-template-columns: 1fr; }
html[data-prism-surface="popover"] .prism-app { padding: 8px; gap: 6px; }
html[data-prism-surface="popover"] .prism-card { padding: 8px; border-radius: 10px; }
html[data-prism-surface="popover"] .pui-list { max-height: 235px; }
.pui-inline-wrap { display: inline-flex; align-items: center; gap: 4px; vertical-align: middle; margin-left: 4px; flex-wrap: wrap; }
.pui-slot-bar {
  display: flex; flex-wrap: wrap; align-items: center; gap: 6px;
  padding: 8px 11px; margin: 8px 0; border-radius: 12px;
  background: var(--prism-glass-bg);
  backdrop-filter: blur(18px) saturate(185%); -webkit-backdrop-filter: blur(18px) saturate(185%);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-sm);
}
.pui-fab {
  position: fixed; z-index: 2147483640;
  display: inline-flex; align-items: center; gap: 6px;
  padding: 9px 15px; border-radius: 999px;
  border: 1px solid var(--prism-glass-border);
  background: var(--prism-accent); color: #fff;
  font-size: 13px; font-weight: 600; cursor: pointer;
  box-shadow: 0 10px 28px rgba(79, 70, 229, 0.36), inset 0 1px 0 rgba(255,255,255,0.28);
  transition: transform .16s cubic-bezier(0.22, 1, 0.36, 1), box-shadow .16s ease;
}
.pui-fab:hover { transform: translateY(-2px); box-shadow: 0 14px 32px rgba(79, 70, 229, 0.46); }
.pui-drawer {
  position: fixed; z-index: 2147483641; width: min(440px, 92vw);
  display: flex; flex-direction: column; gap: 8px; padding: 12px;
  background: var(--prism-glass-bg);
  backdrop-filter: blur(22px) saturate(190%); -webkit-backdrop-filter: blur(22px) saturate(190%);
  border: 1px solid var(--prism-glass-border); border-radius: 14px;
  box-shadow: var(--prism-shadow-lg); color: var(--prism-text);
  animation: puiFadeSlide .18s cubic-bezier(0.22, 1, 0.36, 1);
}
.pui-collapse-bar {
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
  padding: 7px 11px; margin: 4px 0; border-radius: 10px; font-size: 12px;
  color: var(--prism-text-muted); background: var(--prism-glass-bg);
  backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px);
  border: 1px dashed var(--prism-border);
}
.pui-page-divider {
  text-align: center; padding: 7px 14px; margin: 10px 0; border-radius: 10px;
  font-size: 12px; font-weight: 600; color: var(--prism-text-muted);
  background: var(--prism-glass-bg); backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-sm);
}
.pui-toast-stack {
  position: fixed; top: 18px; right: 18px; z-index: 2147483647;
  display: flex; flex-direction: column; gap: 6px; pointer-events: none;
}
.pui-toast {
  padding: 8px 14px; border-radius: 10px; font-size: 12.5px; font-weight: 600;
  background: var(--prism-glass-bg); color: var(--prism-text);
  backdrop-filter: blur(18px) saturate(185%); -webkit-backdrop-filter: blur(18px) saturate(185%);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-lg);
  animation: puiFadeSlide .18s cubic-bezier(0.22, 1, 0.36, 1);
}
.pui-toast.is-ok, .pui-toast.is-success { border-color: var(--prism-success); color: var(--prism-success); }
.pui-toast.is-warn, .pui-toast.is-warning { border-color: var(--prism-warn); color: var(--prism-warn); }
.pui-toast.is-err, .pui-toast.is-error { border-color: var(--prism-danger); color: var(--prism-danger); }
.pui-lightbox-backdrop {
  position: fixed; inset: 0; z-index: 2147483646; background: rgba(10, 12, 18, 0.86);
  backdrop-filter: blur(8px); -webkit-backdrop-filter: blur(8px);
  display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 12px;
  user-select: none;
}
.pui-lightbox-stage {
  flex: 1; width: 100%; display: flex; align-items: center; justify-content: center; overflow: hidden;
}
.pui-lightbox-img {
  max-width: 92vw; max-height: 82vh; border-radius: 10px;
  box-shadow: 0 16px 48px rgba(0, 0, 0, 0.55); cursor: grab; will-change: transform;
}
.pui-lightbox-img.is-dragging { cursor: grabbing; }
.pui-lightbox-bar {
  display: flex; flex-wrap: wrap; align-items: center; gap: 6px; padding: 7px 12px; margin-bottom: 18px;
  border-radius: 999px; background: var(--prism-glass-bg);
  backdrop-filter: blur(18px) saturate(185%); -webkit-backdrop-filter: blur(18px) saturate(185%);
  border: 1px solid var(--prism-glass-border); box-shadow: var(--prism-shadow-lg);
}
.pui-sanitized { font-size: 13.5px; line-height: 1.65; color: var(--prism-text); word-break: break-word; }
.pui-sanitized img { max-width: 100%; height: auto; border-radius: 8px; }
.pui-sanitized a { color: var(--prism-accent); text-decoration: none; }
.pui-sanitized a:hover { text-decoration: underline; }
.pui-sanitized pre, .pui-sanitized code {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  background: var(--prism-surface-2); border-radius: 6px; padding: 2px 5px; font-size: 12px;
}
.pui-sanitized pre { padding: 8px 10px; overflow: auto; border: 1px solid var(--prism-border); }
.pui-sanitized blockquote { margin: 6px 0; padding: 4px 10px; border-left: 3px solid var(--prism-accent); background: var(--prism-accent-soft); border-radius: 0 6px 6px 0; }
.pui-sanitized hr { border: none; border-top: 1px solid var(--prism-border); margin: 12px 0; }

"""#

    static let prismUiFactoryScript: String = #"""
(function __createPrismUI(opts) {
  'use strict';
  const _opts = opts && typeof opts === 'object' ? opts : {};
  const P = _opts.plugin || (typeof window !== 'undefined' ? window.prismPlugin : undefined);
  const D = document;
  const A = Object.assign;
  const F = (v) => typeof v === 'function';
  const on = (n, e, f, o) => n.addEventListener(e, f, o);

  let _raf = 0;
  let _viewFn = null;
  let _root = null;
  let _mounted = false;
  const _mountedRoots = new Set();
  const _stateListeners = new Set();
  let _customMap = new Map();
  let _customUsed = new Set();
  let _customIdx = 0;
  let _activeMenuClose = null;
  const _tableSort = new Map();
  const _listCap = new Map();
  const _lastShiftKey = new Map();
  const _rawMap = new WeakMap();
  const _proxyMap = new WeakMap();

  function isHeadless() {
    const ctx = P && P.context;
    return Boolean(ctx && (ctx.isBackground === true || ctx.surface === 'headless'));
  }

  function isRawNative(v) {
    if (!v || typeof v !== 'object') return true;
    if (typeof Node !== 'undefined' && v instanceof Node) return true;
    if (typeof Blob !== 'undefined' && v instanceof Blob) return true;
    if (typeof File !== 'undefined' && v instanceof File) return true;
    if (typeof FormData !== 'undefined' && v instanceof FormData) return true;
    if (v instanceof ArrayBuffer || ArrayBuffer.isView(v)) return true;
    if (v instanceof Date || v instanceof RegExp || v instanceof Promise || v instanceof Error) return true;
    if (typeof URL !== 'undefined' && v instanceof URL) return true;
    if (typeof URLSearchParams !== 'undefined' && v instanceof URLSearchParams) return true;
    if (v instanceof WeakMap || v instanceof WeakSet) return true;
    if (typeof EventTarget !== 'undefined' && v instanceof EventTarget) return true;
    return false;
  }

  function sched() {
    if ((!_mounted && _mountedRoots.size === 0 && _stateListeners.size === 0) || _raf) return;
    _raf = requestAnimationFrame(() => {
      _raf = 0;
      if (_mounted && _viewFn) render();
      for (const entry of Array.from(_mountedRoots)) {
        try {
          if (entry.root && entry.root.isConnected !== false) {
            renderInto(entry.root, entry.viewFn);
          } else {
            _mountedRoots.delete(entry);
          }
        } catch (e) { console.error(e); }
      }
      for (const cb of Array.from(_stateListeners)) {
        try { cb(); } catch (e) { console.error(e); }
      }
    });
  }

  const ARR_MUTATORS = new Set(['push', 'pop', 'shift', 'unshift', 'splice', 'sort', 'reverse', 'fill', 'copyWithin']);

  function wrap(v) {
    if (!v || typeof v !== 'object') return v;
    if (_rawMap.has(v)) return v;
    if (_proxyMap.has(v)) return _proxyMap.get(v);
    if (isRawNative(v)) return v;

    if (v instanceof Set || v instanceof Map) {
      const px = new Proxy(v, {
        get(t, k) {
          const fn = Reflect.get(t, k);
          if (!F(fn)) return fn;
          return function (...args) {
            const res = fn.apply(t, args);
            if (k === 'add' || k === 'delete' || k === 'clear' || k === 'set') sched();
            return res;
          };
        }
      });
      _rawMap.set(px, v);
      _proxyMap.set(v, px);
      return px;
    }

    if (Array.isArray(v)) {
      const px = new Proxy(v, {
        get(t, k) {
          const r = Reflect.get(t, k);
          if (F(r) && ARR_MUTATORS.has(String(k))) {
            return function (...args) {
              const rawArgs = args.map((a) => _rawMap.get(a) || a);
              const res = r.apply(t, rawArgs);
              sched();
              return res;
            };
          }
          return (r && typeof r === 'object') ? wrap(r) : r;
        },
        set(t, k, val) {
          const old = t[k];
          const raw = _rawMap.get(val) || val;
          if (Object.is(old, raw)) return true;
          t[k] = raw;
          sched();
          return true;
        },
        deleteProperty(t, k) {
          if (!(k in t)) return true;
          delete t[k];
          sched();
          return true;
        }
      });
      _rawMap.set(px, v);
      _proxyMap.set(v, px);
      return px;
    }

    const proto = Object.getPrototypeOf(v);
    if (proto !== Object.prototype && proto !== null) return v;

    const px = new Proxy(v, {
      get(t, k) {
        const r = Reflect.get(t, k);
        return (r && typeof r === 'object') ? wrap(r) : r;
      },
      set(t, k, val) {
        const old = t[k];
        const raw = _rawMap.get(val) || val;
        if (Object.is(old, raw)) return true;
        t[k] = raw;
        sched();
        return true;
      },
      deleteProperty(t, k) {
        if (!(k in t)) return true;
        delete t[k];
        sched();
        return true;
      }
    });
    _rawMap.set(px, v);
    _proxyMap.set(v, px);
    return px;
  }

  function deepCloneValue(v) {
    if (!v || typeof v !== 'object' || isRawNative(v)) return v;
    if (v instanceof Set) return new Set(Array.from(v, deepCloneValue));
    if (v instanceof Map) return new Map(Array.from(v, ([mk, mv]) => [deepCloneValue(mk), deepCloneValue(mv)]));
    if (Array.isArray(v)) return v.map(deepCloneValue);
    const out = {};
    for (const k of Object.keys(v)) out[k] = deepCloneValue(v[k]);
    return out;
  }

  function state(initial) {
    return wrap(initial && typeof initial === 'object' ? initial : {});
  }

  function resetState(stateObj, initial) {
    const t = _rawMap.get(stateObj) || stateObj;
    if (!t || typeof t !== 'object') return;
    for (const k of Object.keys(t)) delete t[k];
    if (initial && typeof initial === 'object') {
      const rawInit = _rawMap.get(initial) || initial;
      for (const k of Object.keys(rawInit)) t[k] = deepCloneValue(rawInit[k]);
    }
    sched();
  }

  function el(tag, cls, txt) {
    const e = D.createElement(tag);
    if (cls) e.className = cls;
    if (txt !== undefined && txt !== null) e.textContent = String(txt);
    return e;
  }

  function bindEvent(node, type, handler) {
    if (!node._puiHandlers) node._puiHandlers = {};
    if (!node._puiBound) node._puiBound = {};
    node._puiHandlers[type] = handler;
    if (!node._puiBound[type]) {
      node._puiBound[type] = true;
      on(node, type, (ev) => {
        const fn = node._puiHandlers && node._puiHandlers[type];
        if (F(fn)) return fn(ev);
      });
    }
  }

  function toNode(x) {
    if (x === null || x === undefined || x === false) return null;
    if (typeof Node !== 'undefined' && x instanceof Node) return x;
    if (typeof x === 'string' || typeof x === 'number') return D.createTextNode(String(x));
    if (typeof x === 'object' && F(x._render)) return x._render();
    return null;
  }

  function flattenNodes(kids, out) {
    if (!kids) return out;
    const arr = Array.isArray(kids) ? kids : [kids];
    for (let i = 0; i < arr.length; i++) {
      const c = arr[i];
      if (Array.isArray(c)) flattenNodes(c, out);
      else {
        const n = toNode(c);
        if (n) out.push(n);
      }
    }
    return out;
  }

  function appendAll(parent, kids) {
    const list = flattenNodes(kids, []);
    for (let i = 0; i < list.length; i++) parent.appendChild(list[i]);
  }

  function patchNode(cur, next) {
    if (cur === next) return cur;
    if (cur.nodeType === 3 && next.nodeType === 3) {
      if (cur.textContent !== next.textContent) cur.textContent = next.textContent;
      return cur;
    }
    if (cur.nodeType !== next.nodeType || cur.tagName !== next.tagName) return next;
    if (cur._puiCustom || next._puiCustom) return next;

    const tag = cur.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA') {
      const rootNode = typeof cur.getRootNode === 'function' ? cur.getRootNode() : null;
      const activeEl = (rootNode && 'activeElement' in rootNode && rootNode.activeElement) || D.activeElement;
      const isFocused = activeEl === cur;
      if (!cur._puiComposing && 'value' in next && cur.value !== next.value) {
        let selStart = null;
        let selEnd = null;
        let selDir = 'none';
        if (isFocused) {
          try {
            selStart = cur.selectionStart;
            selEnd = cur.selectionEnd;
            selDir = cur.selectionDirection || 'none';
          } catch {}
        }
        cur.value = next.value;
        if (isFocused && selStart !== null && selEnd !== null && typeof cur.setSelectionRange === 'function') {
          try {
            const maxLen = cur.value.length;
            cur.setSelectionRange(Math.min(selStart, maxLen), Math.min(selEnd, maxLen), selDir);
          } catch {}
        }
      }
      if ('checked' in next && cur.checked !== next.checked) cur.checked = next.checked;
      if (cur.disabled !== next.disabled) cur.disabled = next.disabled;
      if (cur.placeholder !== next.placeholder) cur.placeholder = next.placeholder;
      if (cur.type !== next.type) cur.type = next.type;
    } else if (tag === 'BUTTON') {
      if (cur.disabled !== next.disabled && !cur.classList.contains('is-loading')) cur.disabled = next.disabled;
    }

    if (tag === 'IMG') {
      const nextSrc = next.getAttribute ? next.getAttribute('src') : next.src;
      const curSrc = cur.getAttribute ? cur.getAttribute('src') : cur.src;
      if (nextSrc !== curSrc) {
        if (nextSrc == null) cur.removeAttribute && cur.removeAttribute('src');
        else if (cur.setAttribute) cur.setAttribute('src', nextSrc);
        else cur.src = nextSrc;
      }
    }

    if (cur.className !== next.className) {
      const keepLoad = cur.classList && cur.classList.contains('is-loading');
      const keepDrag = cur.classList && cur.classList.contains('is-dragover');
      cur.className = next.className;
      if (keepLoad) cur.classList.add('is-loading');
      if (keepDrag) cur.classList.add('is-dragover');
    }

    if (next.title !== undefined && cur.title !== next.title) cur.title = next.title;

    const nStyle = next.style;
    const cStyle = cur.style;
    if (nStyle && cStyle && nStyle.cssText !== cStyle.cssText) {
      cStyle.cssText = nStyle.cssText;
    }

    if (next._puiHandlers) {
      for (const evType of Object.keys(next._puiHandlers)) {
        bindEvent(cur, evType, next._puiHandlers[evType]);
      }
    }
    if (next._puiOnComposeDone) cur._puiOnComposeDone = next._puiOnComposeDone;
    if (next.dataset && cur.dataset && next.dataset.k !== cur.dataset.k) {
      if (next.dataset.k) cur.dataset.k = next.dataset.k;
      else delete cur.dataset.k;
    }
    if (next._puiKey !== undefined) cur._puiKey = next._puiKey;

    if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'IMG') {
      const nextKids = Array.from(next.childNodes || []);
      patchChildren(cur, nextKids);
    }
    return cur;
  }

  function patchChildren(parent, nextKids) {
    const oldKids = Array.from(parent.childNodes || []);
    const oldByKey = new Map();
    for (let i = 0; i < oldKids.length; i++) {
      const ch = oldKids[i];
      const k = ch._puiKey || (ch.dataset && ch.dataset.k);
      if (k) oldByKey.set(String(k), ch);
    }

    const usedOld = new Set();
    const resolved = [];
    for (let i = 0; i < nextKids.length; i++) {
      const nk = nextKids[i];
      const key = nk._puiKey || (nk.dataset && nk.dataset.k);
      let match = null;
      if (key && oldByKey.has(String(key))) {
        match = oldByKey.get(String(key));
      } else if (!key && i < oldKids.length) {
        const cand = oldKids[i];
        const candKey = cand._puiKey || (cand.dataset && cand.dataset.k);
        if (!candKey && !usedOld.has(cand)) match = cand;
      }
      if (match) {
        usedOld.add(match);
        resolved.push(patchNode(match, nk));
      } else {
        resolved.push(nk);
      }
    }

    for (let i = 0; i < oldKids.length; i++) {
      if (!usedOld.has(oldKids[i]) && !resolved.includes(oldKids[i])) {
        if (oldKids[i].remove) oldKids[i].remove();
        else if (parent.removeChild) parent.removeChild(oldKids[i]);
      }
    }

    for (let i = 0; i < resolved.length; i++) {
      const target = resolved[i];
      const currentAtI = parent.childNodes ? parent.childNodes[i] : null;
      if (currentAtI !== target) {
        if (parent.insertBefore) parent.insertBefore(target, currentAtI || null);
        else if (parent.appendChild) parent.appendChild(target);
      }
    }
  }

  let _kernelKnown = Boolean(P && P.capabilities && P.capabilities.kernelGranted);
  on(window, 'prism:kernel-status', (ev) => {
    if (ev && ev.detail && typeof ev.detail.kernelGranted === 'boolean') {
      _kernelKnown = ev.detail.kernelGranted;
      sched();
    }
  });

  function closeGlassMenu() {
    if (_activeMenuClose) {
      _activeMenuClose();
      _activeMenuClose = null;
    }
  }

  function openGlassMenu(anchorEl, items, currentValue, onPick) {
    closeGlassMenu();
    const menu = el('div', 'pui-menu-portal');
    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      const btn = el('button', 'pui-menu-item' + (currentValue !== undefined && String(item.value) === String(currentValue) ? ' is-active' : ''), item.label);
      btn.type = 'button';
      on(btn, 'click', async (ev) => {
        ev.stopPropagation();
        closeGlassMenu();
        if (F(onPick)) {
          try { await onPick(item); } catch (e) {
            if (P && P.ui && P.ui.toast) void P.ui.toast((e && e.message) || String(e), 'error');
          }
        }
      });
      menu.appendChild(btn);
    }
    const rootNode = anchorEl && typeof anchorEl.getRootNode === 'function' ? anchorEl.getRootNode() : D;
    const portalHost = (rootNode && rootNode !== D && typeof rootNode.appendChild === 'function')
      ? (rootNode.querySelector ? (rootNode.querySelector('.pui-shadow-root') || rootNode) : rootNode)
      : D.body;
    portalHost.appendChild(menu);

    const rect = anchorEl.getBoundingClientRect ? anchorEl.getBoundingClientRect() : { left: 12, top: 12, bottom: 44, width: 160 };
    const vw = window.innerWidth || 400;
    const vh = window.innerHeight || 520;
    const mw = Math.max(140, rect.width || 160);
    menu.style.minWidth = mw + 'px';
    const mh = Math.min(240, menu.scrollHeight || 180);
    const left = Math.max(6, Math.min(vw - mw - 6, rect.left));
    const openUp = (vh - rect.bottom) < mh + 10 && rect.top > mh + 10;
    const top = openUp ? Math.max(6, rect.top - mh - 4) : Math.min(vh - mh - 6, rect.bottom + 4);
    menu.style.left = left + 'px';
    menu.style.top = top + 'px';

    const evRoot = (rootNode && rootNode !== D && typeof rootNode.addEventListener === 'function') ? rootNode : D;
    const onDown = (ev) => {
      const target = ev.composedPath ? ev.composedPath()[0] : ev.target;
      if (!menu.contains(target) && !anchorEl.contains(target)) closeGlassMenu();
    };
    const onKey = (ev) => { if (ev.key === 'Escape') closeGlassMenu(); };
    setTimeout(() => {
      evRoot.addEventListener('pointerdown', onDown, true);
      D.addEventListener('pointerdown', onDown, true);
      D.addEventListener('keydown', onKey, true);
    }, 0);
    _activeMenuClose = () => {
      evRoot.removeEventListener('pointerdown', onDown, true);
      D.removeEventListener('pointerdown', onDown, true);
      D.removeEventListener('keydown', onKey, true);
      if (menu.remove) menu.remove();
    };
  }

  function wrapField(control, opts) {
    const o = opts || {};
    if (!o.label && !o.hint) return control;
    const f = el('div', 'pui-field');
    if (o.id) f._puiKey = 'fld_' + o.id;
    if (o.label) f.appendChild(el('label', 'pui-field-label', o.label));
    f.appendChild(control);
    if (o.hint) f.appendChild(el('div', 'pui-field-hint', o.hint));
    return f;
  }

  function button(spec) {
    const sp = spec || {};
    const v = sp.variant;
    const cls = 'prism-btn' + (v === 'primary' || v === 'danger' || v === 'ghost' ? ' prism-btn-' + v : '') + (sp.size === 'sm' ? ' prism-btn-sm' : '') + (sp.loading ? ' is-loading' : '');
    const b = el('button', cls, sp.label || '');
    b.type = 'button';
    if (sp.disabled) b.disabled = true;
    if (sp.title) b.title = sp.title;
    bindEvent(b, 'click', async (ev) => {
      if (b.disabled || b.classList.contains('is-loading') || !F(sp.onClick)) return;
      try {
        const ret = sp.onClick(ev);
        if (ret && F(ret.then)) {
          b.disabled = true;
          b.classList.add('is-loading');
          try { await ret; } finally {
            b.disabled = Boolean(sp.disabled);
            b.classList.remove('is-loading');
          }
        }
      } catch (err) {
        const msg = err && err.message ? err.message : String(err);
        if (P && P.ui && P.ui.toast) void P.ui.toast(msg, 'error');
      }
    });
    return b;
  }

  function badge(txt, tone) {
    const t = tone === 'live' || tone === 'success' || tone === 'warn' || tone === 'danger' || tone === 'accent' ? tone : '';
    return el('span', 'prism-badge' + (t ? ' is-' + t : ''), txt);
  }

  function row(children, opts) {
    if (children && !Array.isArray(children) && typeof children === 'object' && !(typeof Node !== 'undefined' && children instanceof Node) && 'children' in children) {
      opts = children;
      children = children.children;
    }
    const r = el('div', 'prism-row');
    if (opts && opts.wrap) r.style.flexWrap = 'wrap';
    if (opts && opts.justify) r.style.justifyContent = opts.justify;
    if (opts && opts.gap !== undefined) r.style.gap = opts.gap + 'px';
    appendAll(r, children);
    return r;
  }

  function stack(children, opts) {
    if (children && !Array.isArray(children) && typeof children === 'object' && !(typeof Node !== 'undefined' && children instanceof Node) && 'children' in children) {
      opts = children;
      children = children.children;
    }
    const s = el('div', 'pui-stack');
    if (opts && opts.gap !== undefined) s.style.gap = opts.gap + 'px';
    appendAll(s, children);
    return s;
  }

  function grid(cols, children, opts) {
    const g = el('div', 'pui-grid');
    g.style.gridTemplateColumns = 'repeat(' + Math.max(1, Number(cols) || 2) + ', minmax(0, 1fr))';
    if (opts && opts.gap !== undefined) g.style.gap = opts.gap + 'px';
    appendAll(g, children);
    return g;
  }

  function text(txt, opts) {
    if (txt && typeof txt === 'object' && ('text' in txt || 'content' in txt)) {
      opts = txt;
      txt = txt.text !== undefined ? txt.text : txt.content;
    }
    const t = el('div', opts && opts.muted ? 'prism-muted' : '');
    t.textContent = txt === undefined || txt === null ? '' : String(txt);
    if (opts && opts.size) t.style.fontSize = opts.size + 'px';
    if (opts && opts.weight) t.style.fontWeight = String(opts.weight);
    if (opts && opts.truncate) {
      t.style.whiteSpace = 'nowrap';
      t.style.overflow = 'hidden';
      t.style.textOverflow = 'ellipsis';
    }
    return t;
  }

  function header(opts) {
    const o = opts || {};
    const c = el('div', 'prism-card pui-between');
    c._puiKey = 'pui_hdr';
    const l = row([
      o.icon ? el('span', '', o.icon) : null,
      el('span', 'pui-title', o.title || ''),
      o.badge ? badge(o.badge.text, o.badge.tone) : null
    ], { gap: 6 });
    l.style.minWidth = '0';
    const bs = [];
    if (o.surfaceSwitcher !== false && P && P.ui) {
      const sf = (P.context && P.context.surface) || 'popover';
      if (sf !== 'popover' && P.ui.openPopover) bs.push(button({ label: '🪟 悬浮', variant: 'ghost', size: 'sm', onClick: () => P.ui.openPopover({ width: 400, height: 520 }) }));
      if (sf !== 'split' && P.ui.openSplit) bs.push(button({ label: '分屏', variant: 'ghost', size: 'sm', onClick: () => P.ui.openSplit({ ratio: 0.38, lockToTab: true }) }));
      if (sf !== 'tab' && P.ui.openTab && P.capabilities && P.capabilities.fullTabSurface) bs.push(button({ label: '工作台', variant: 'ghost', size: 'sm', onClick: () => P.ui.openTab({ singleton: true }) }));
    }
    if (Array.isArray(o.actions)) for (const a of o.actions) bs.push(button(A({ size: 'sm', variant: 'ghost' }, a)));
    c.appendChild(l);
    c.appendChild(row(bs, { gap: 4 }));
    return c;
  }

  function kernelGate(opts) {
    const o = opts || {};
    if (P && P.permissions && F(P.permissions.getStatus) && !kernelGate._probed) {
      kernelGate._probed = true;
      P.permissions.getStatus().then((s) => {
        if (s && typeof s.kernelUnlocked === 'boolean' && s.kernelUnlocked !== _kernelKnown) {
          _kernelKnown = s.kernelUnlocked;
          sched();
        }
      }).catch(() => {});
    }
    if (_kernelKnown) return null;
    const b = el('div', 'prism-card pui-stack');
    b._puiKey = 'pui_kg';
    b.style.borderColor = 'var(--prism-accent)';
    b.appendChild(text(o.description || o.reason || '需要授予内核特权', { muted: true, size: 12 }));
    b.appendChild(button({
      label: '⚡ 一键授权内核特权',
      variant: 'primary',
      onClick: async () => {
        if (!P || !P.permissions) return;
        const r = await P.permissions.requestKernelAccess(o.reason || '');
        if (r && r.granted) {
          _kernelKnown = true;
          sched();
          if (F(o.onUnlocked)) await o.onUnlocked();
        }
      }
    }));
    return b;
  }

  function statusBar(opts) {
    const o = opts || {};
    const hasProg = typeof o.progress === 'number' && Number.isFinite(o.progress);
    if (!o.text && !hasProg) return null;
    const box = el('div', 'pui-status' + (o.kind === 'ok' ? ' is-ok' : o.kind === 'err' ? ' is-err' : ''));
    box._puiKey = 'pui_status';
    if (o.text) box.appendChild(el('div', '', o.text));
    if (hasProg) {
      const w = el('div', 'pui-prog');
      const b = el('div', 'pui-prog-bar');
      b.style.width = Math.max(0, Math.min(100, o.progress)) + '%';
      w.appendChild(b);
      box.appendChild(w);
    }
    return box;
  }

  function toolbar(opts) {
    const o = opts || {};
    return grid(o.columns || 2, (o.items || []).map((it) => button(it)));
  }

  function input(opts) {
    const o = opts || {};
    const inp = el('input', 'prism-input' + (o.clearable ? ' has-clear' : ''));
    inp.type = o.type || 'text';
    if (o.id) { inp.dataset.k = 'inp_' + o.id; inp._puiKey = 'inp_' + o.id; }
    if (o.placeholder) inp.placeholder = o.placeholder;
    if (o.value !== undefined) inp.value = String(o.value);
    if (o.disabled) inp.disabled = true;
    if (o.width) inp.style.width = typeof o.width === 'number' ? o.width + 'px' : String(o.width);
    if (o.style && typeof o.style === 'string') inp.style.cssText += ';' + o.style;
    inp._puiOnComposeDone = o.onInput;
    bindEvent(inp, 'compositionstart', () => { inp._puiComposing = true; });
    bindEvent(inp, 'compositionend', () => {
      inp._puiComposing = false;
      if (F(inp._puiOnComposeDone)) inp._puiOnComposeDone(inp.value);
    });
    bindEvent(inp, 'input', () => {
      if (!inp._puiComposing && F(inp._puiOnComposeDone)) inp._puiOnComposeDone(inp.value);
    });
    if (F(o.onEnter) || F(o.onKeyDown)) {
      bindEvent(inp, 'keydown', (e) => {
        if (F(o.onKeyDown)) o.onKeyDown(e, inp);
        if (F(o.onEnter) && e.key === 'Enter' && !inp._puiComposing) o.onEnter(inp.value);
      });
    }
    if (!o.clearable) return wrapField(inp, o);
    const wrapBox = el('div', 'pui-input-wrap');
    if (o.id) wrapBox._puiKey = 'wrap_' + o.id;
    wrapBox.appendChild(inp);
    if (o.value) {
      const clr = el('button', 'pui-clear-btn', '×');
      clr.type = 'button';
      bindEvent(clr, 'click', () => {
        inp.value = '';
        if (F(o.onInput)) o.onInput('');
      });
      wrapBox.appendChild(clr);
    }
    return wrapField(wrapBox, o);
  }

  function textarea(opts) {
    const o = opts || {};
    const ta = el('textarea', 'prism-textarea');
    if (o.id) { ta.dataset.k = 'ta_' + o.id; ta._puiKey = 'ta_' + o.id; }
    if (o.placeholder) ta.placeholder = o.placeholder;
    if (o.value !== undefined) ta.value = String(o.value);
    if (o.rows) ta.rows = o.rows;
    if (o.disabled) ta.disabled = true;
    ta._puiOnComposeDone = o.onInput;
    bindEvent(ta, 'compositionstart', () => { ta._puiComposing = true; });
    bindEvent(ta, 'compositionend', () => {
      ta._puiComposing = false;
      if (F(ta._puiOnComposeDone)) ta._puiOnComposeDone(ta.value);
    });
    bindEvent(ta, 'input', () => {
      if (!ta._puiComposing && F(ta._puiOnComposeDone)) ta._puiOnComposeDone(ta.value);
      if (F(o.onSelectionChange)) o.onSelectionChange({ start: ta.selectionStart || 0, end: ta.selectionEnd || 0 });
    });
    if (F(o.onKeyDown)) {
      bindEvent(ta, 'keydown', o.onKeyDown);
    }
    if (F(o.onSelectionChange)) {
      const emitSel = () => o.onSelectionChange({ start: ta.selectionStart || 0, end: ta.selectionEnd || 0 });
      bindEvent(ta, 'keyup', emitSel);
      bindEvent(ta, 'click', emitSel);
      bindEvent(ta, 'select', emitSel);
    }
    if (!o.clearable) return wrapField(ta, o);
    const wrapBox = el('div', 'pui-input-wrap');
    if (o.id) wrapBox._puiKey = 'wrap_ta_' + o.id;
    wrapBox.appendChild(ta);
    if (o.value) {
      const clr = el('button', 'pui-clear-btn', '×');
      clr.type = 'button';
      clr.style.top = '7px';
      bindEvent(clr, 'click', () => {
        ta.value = '';
        if (F(o.onInput)) o.onInput('');
      });
      wrapBox.appendChild(clr);
    }
    return wrapField(wrapBox, o);
  }

  function select(opts) {
    const o = opts || {};
    const options = Array.isArray(o.options) ? o.options : [];
    const current = options.find((op) => String(op.value) === String(o.value)) || options[0];
    const btn = el('button', 'pui-select-trigger');
    btn.type = 'button';
    if (o.id) { btn.dataset.k = 'sel_' + o.id; btn._puiKey = 'sel_' + o.id; }
    if (o.disabled) btn.disabled = true;
    const lblSpan = el('span', '', current ? (current.label !== undefined ? current.label : current.value) : '');
    lblSpan.style.overflow = 'hidden';
    lblSpan.style.textOverflow = 'ellipsis';
    lblSpan.style.whiteSpace = 'nowrap';
    btn.appendChild(lblSpan);
    btn.appendChild(el('span', 'prism-muted', '▾'));
    bindEvent(btn, 'click', (ev) => {
      ev.stopPropagation();
      if (btn.disabled) return;
      openGlassMenu(
        btn,
        options.map((op) => ({ value: String(op.value), label: op.label !== undefined ? String(op.label) : String(op.value) })),
        o.value,
        (picked) => { if (F(o.onChange)) o.onChange(picked.value); }
      );
    });
    return wrapField(btn, o);
  }

  function filterBar(opts) {
    const o = opts || {};
    const box = el('div', 'pui-stack');
    if (Array.isArray(o.tabs) && o.tabs.length) {
      const tabs = o.tabs.map((t) => button({
        label: typeof t.count === 'number' ? t.label + '(' + t.count + ')' : t.label,
        variant: o.activeTab === t.id ? 'primary' : 'ghost',
        size: 'sm',
        onClick: () => { if (o.onTabChange) o.onTabChange(t.id); }
      }));
      const tabWrap = el('div', 'pui-filter-tabs');
      appendAll(tabWrap, tabs);
      box.appendChild(tabWrap);
    }
    const hasSearch = F(o.onSearch) || o.search !== undefined;
    const hasToggles = Array.isArray(o.toggles) && o.toggles.length > 0;
    if (hasSearch || hasToggles) {
      const r = row([], { wrap: true, gap: 6 });
      if (hasSearch) {
        const inp = input({ id: o.searchId || 'filter', value: o.search || '', placeholder: o.searchPlaceholder || '搜索过滤...', clearable: true, onInput: o.onSearch });
        inp.style.flex = '1';
        inp.style.minWidth = '120px';
        r.appendChild(inp);
      }
      if (hasToggles) {
        for (const tg of o.toggles) {
          const lbl = el('label', 'prism-muted');
          lbl.style.cssText = 'display:inline-flex;align-items:center;gap:4px;cursor:pointer;white-space:nowrap;font-size:11px';
          const cb = el('input', 'pui-check');
          cb.type = 'checkbox';
          cb.checked = Boolean(tg.checked);
          bindEvent(cb, 'change', () => { if (tg.onChange) tg.onChange(cb.checked); });
          lbl.appendChild(cb);
          lbl.appendChild(el('span', '', tg.label));
          r.appendChild(lbl);
        }
      }
      box.appendChild(r);
    }
    return box;
  }

  function batchBar(opts) {
    const o = opts || {};
    return row([
      text(o.summaryText || '', { muted: true, size: 11 }),
      row((o.actions || []).map((a) => button(A({ size: 'sm' }, a))), { gap: 4 })
    ], { justify: 'space-between', wrap: true });
  }

  function card(spec) {
    const sp = spec || {};
    const c = el('div', 'pui-item');
    if (sp.key) { c.dataset.k = String(sp.key); c._puiKey = String(sp.key); }
    const top = el('div', 'pui-item-top');
    if (sp.selectable) {
      const cb = el('input', 'pui-check');
      cb.type = 'checkbox';
      cb.checked = Boolean(sp.selected);
      bindEvent(cb, 'click', (ev) => {
        if (F(sp.onSelect)) sp.onSelect(cb.checked, Boolean(ev && ev.shiftKey));
      });
      top.appendChild(cb);
    }
    if (sp.thumb) {
      const im = el('img', 'pui-thumb');
      im.src = sp.thumb;
      im.loading = 'lazy';
      top.appendChild(im);
    }
    const main = el('div', 'pui-stack');
    main.style.flex = '1';
    main.style.gap = '2px';
    const ttl = el('div', 'pui-item-title', sp.title || '');
    if (sp.subtitle) ttl.title = sp.subtitle;
    main.appendChild(ttl);
    if (sp.subtitle) main.appendChild(el('div', 'pui-item-sub', sp.subtitle));
    if (Array.isArray(sp.tags) && sp.tags.length) {
      main.appendChild(row(sp.tags.map((tg) => badge(tg.text, tg.tone)), { wrap: true, gap: 4 }));
    }
    top.appendChild(main);
    c.appendChild(top);
    if ((sp.actions && sp.actions.length) || (sp.moreActions && sp.moreActions.length)) {
      const actRow = row((sp.actions || []).map((a) => button(A({ size: 'sm' }, a))), { wrap: true, gap: 4 });
      if (sp.moreActions && sp.moreActions.length) {
        const moreBtn = button({ label: '更多 ▾', size: 'sm', variant: 'ghost' });
        bindEvent(moreBtn, 'click', (ev) => {
          ev.stopPropagation();
          openGlassMenu(
            moreBtn,
            sp.moreActions.map((m, idx) => ({ value: String(idx), label: m.label, action: m.onClick })),
            undefined,
            async (picked) => { if (F(picked.action)) await picked.action(); }
          );
        });
        actRow.appendChild(moreBtn);
      }
      c.appendChild(actRow);
    }
    return c;
  }

  function list(opts) {
    const o = opts || {};
    const items = Array.isArray(o.items) ? o.items : [];
    const listId = o.id || 'default';
    const wrapEl = el('div', 'pui-list');
    wrapEl.dataset.k = 'list_' + listId;
    wrapEl._puiKey = 'list_' + listId;
    if (o.maxHeight) wrapEl.style.maxHeight = typeof o.maxHeight === 'number' ? o.maxHeight + 'px' : String(o.maxHeight);

    if (!items.length) {
      const emp = el('div', 'pui-empty');
      emp.appendChild(el('span', '', '🫧'));
      emp.appendChild(el('span', '', o.emptyText || '暂无数据'));
      wrapEl.appendChild(emp);
      return wrapEl;
    }

    const cap = items.length > 150 ? (_listCap.get(listId) || 120) : items.length;
    const renderCount = Math.min(items.length, cap);
    const keys = items.map((it, idx) => F(o.getKey) ? o.getKey(it, idx) : String(idx));

    for (let i = 0; i < renderCount; i++) {
      const it = items[i];
      const k = keys[i];
      const rendered = F(o.renderItem) ? o.renderItem(it, i) : it;
      let node;
      if (typeof Node !== 'undefined' && rendered instanceof Node) {
        node = rendered;
      } else {
        const sp = A({}, rendered, { key: k });
        if (o.selectable && sp.selectable === undefined) {
          sp.selectable = true;
          sp.selected = Boolean(o.selectedKeys && o.selectedKeys.has(k));
          sp.onSelect = (checked, shiftKey) => {
            if (!o.selectedKeys) return;
            const prevKey = _lastShiftKey.get(listId);
            if (shiftKey && prevKey !== undefined) {
              const a = keys.indexOf(prevKey);
              const b = keys.indexOf(k);
              if (a !== -1 && b !== -1) {
                const lo = Math.min(a, b);
                const hi = Math.max(a, b);
                for (let j = lo; j <= hi; j++) {
                  if (checked) o.selectedKeys.add(keys[j]);
                  else o.selectedKeys.delete(keys[j]);
                }
              }
            } else {
              if (checked) o.selectedKeys.add(k);
              else o.selectedKeys.delete(k);
            }
            _lastShiftKey.set(listId, k);
            if (o.onSelectionChange) o.onSelectionChange(o.selectedKeys);
          };
        }
        node = card(sp);
      }
      if (node && node.dataset && !node.dataset.k) node.dataset.k = k;
      if (node && node._puiKey === undefined) node._puiKey = k;
      if (node) wrapEl.appendChild(node);
    }

    if (items.length > renderCount) {
      wrapEl.appendChild(button({
        label: '加载更多（剩余 ' + (items.length - renderCount) + ' 项）',
        size: 'sm',
        variant: 'ghost',
        onClick: () => { _listCap.set(listId, renderCount + 100); sched(); }
      }));
    }
    return wrapEl;
  }

  function fold(opts) {
    const o = opts || {};
    const det = el('details', 'prism-card pui-fold');
    if (o.open) det.open = true;
    const sum = el('summary', '', null);
    sum.appendChild(el('span', '', o.title || ''));
    sum.appendChild(el('span', 'prism-muted', o.rightText || (det.open ? '收起 ▴' : '展开 ▾')));
    bindEvent(det, 'toggle', () => { if (o.onToggle) o.onToggle(det.open); });
    const body = stack(o.children || []);
    body.style.marginTop = '8px';
    det.appendChild(sum);
    det.appendChild(body);
    return det;
  }

  function dropzone(opts) {
    const o = opts || {};
    const dz = el('div', 'prism-dropzone');
    dz.tabIndex = 0;
    dz.appendChild(el('div', '', o.label || '拖拽文件、点击选择或 Ctrl+V 粘贴'));
    const fi = el('input');
    fi.type = 'file';
    fi.style.display = 'none';
    if (o.accept) fi.accept = o.accept;
    if (o.multiple) fi.multiple = true;
    const handleFiles = (files) => {
      if (!files || !files.length) return;
      if (o.preview !== false) {
        let prevRow = dz.querySelector && dz.querySelector('.pui-dropzone-previews');
        if (!prevRow) { prevRow = el('div', 'pui-dropzone-previews'); dz.appendChild(prevRow); }
        prevRow.textContent = '';
        files.slice(0, 4).forEach((f) => {
          const chip = el('div', 'pui-dz-chip');
          if (f.type && f.type.startsWith('image/') && typeof URL !== 'undefined' && F(URL.createObjectURL)) {
            const im = el('img');
            im.src = URL.createObjectURL(f);
            chip.appendChild(im);
          }
          chip.appendChild(el('span', '', f.name + ' (' + Math.max(1, Math.round((f.size || 0) / 1024)) + 'KB)'));
          prevRow.appendChild(chip);
        });
      }
      if (o.onFiles) o.onFiles(files);
    };
    bindEvent(fi, 'change', () => {
      if (fi.files && fi.files.length) handleFiles(Array.from(fi.files));
      fi.value = '';
    });
    bindEvent(dz, 'click', () => fi.click());
    bindEvent(dz, 'dragover', (e) => { e.preventDefault(); dz.classList.add('is-dragover'); });
    bindEvent(dz, 'dragleave', () => dz.classList.remove('is-dragover'));
    bindEvent(dz, 'drop', (e) => {
      e.preventDefault();
      dz.classList.remove('is-dragover');
      if (e.dataTransfer && e.dataTransfer.files) handleFiles(Array.from(e.dataTransfer.files));
    });
    bindEvent(dz, 'paste', (e) => {
      const items = e.clipboardData && e.clipboardData.items;
      if (!items) return;
      const files = [];
      for (const it of items) if (it.kind === 'file') { const f = it.getAsFile(); if (f) files.push(f); }
      if (files.length) handleFiles(files);
    });
    dz.appendChild(fi);
    return dz;
  }

  function code(txt, opts) {
    if (txt && typeof txt === 'object' && ('code' in txt || 'content' in txt)) {
      opts = txt;
      txt = txt.code !== undefined ? txt.code : txt.content;
    }
    const o = opts || {};
    const pre = el('pre', 'pui-code-pre' + (o.wrap === false ? ' is-nowrap' : ''), txt || '');
    if (o.maxHeight) pre.style.maxHeight = typeof o.maxHeight === 'number' ? o.maxHeight + 'px' : String(o.maxHeight);
    const ctrls = [];
    if (o.wrapToggle !== false) {
      ctrls.push(button({
        label: '换行',
        size: 'sm',
        variant: 'ghost',
        onClick: () => { pre.classList.toggle('is-nowrap'); }
      }));
    }
    if (o.copyable !== false) {
      ctrls.push(button({
        label: '复制',
        size: 'sm',
        variant: 'ghost',
        onClick: async (ev) => {
          if (P && P.clipboard) {
            await P.clipboard.writeText(String(txt || ''));
            const b = ev && ev.currentTarget;
            if (b) { b.textContent = '✓ 已复制'; setTimeout(() => { b.textContent = '复制'; }, 1200); }
            if (P.ui && P.ui.toast) void P.ui.toast('已复制', 'success');
          }
        }
      }));
    }
    const hdr = ctrls.length ? row([text(o.title || 'Code', { muted: true, size: 11 }), row(ctrls, { gap: 4 })], { justify: 'space-between' }) : null;
    const box = stack([hdr, pre], { gap: 4 });
    box.className = 'pui-code-wrap';
    return box;
  }

  function switchControl(opts) {
    const o = opts || {};
    const wrapBox = el('div', 'pui-switch');
    if (o.id) wrapBox._puiKey = 'sw_' + o.id;
    const left = el('div', 'pui-stack');
    left.style.gap = '1px';
    left.appendChild(el('div', 'pui-field-label', o.label || ''));
    if (o.description) left.appendChild(el('div', 'pui-field-hint', o.description));
    const track = el('button', 'pui-switch-track' + (o.checked ? ' is-on' : ''));
    track.type = 'button';
    if (o.disabled) track.disabled = true;
    track.appendChild(el('span', 'pui-switch-thumb'));
    bindEvent(track, 'click', async () => {
      if (track.disabled || track.classList.contains('is-loading') || !F(o.onChange)) return;
      const nextVal = !Boolean(o.checked);
      try {
        const ret = o.onChange(nextVal);
        if (ret && F(ret.then)) {
          track.disabled = true;
          track.classList.add('is-loading');
          try { await ret; } finally {
            track.disabled = Boolean(o.disabled);
            track.classList.remove('is-loading');
          }
        }
      } catch (err) {
        if (P && P.ui && P.ui.toast) void P.ui.toast((err && err.message) || String(err), 'error');
      }
    });
    wrapBox.appendChild(left);
    wrapBox.appendChild(track);
    return wrapBox;
  }

  function slider(opts) {
    const o = opts || {};
    const wrapBox = el('div', 'pui-slider');
    if (o.id) wrapBox._puiKey = 'sl_' + o.id;
    const valStr = String(o.value !== undefined ? o.value : 0) + (o.unit || '');
    const valPill = el('span', 'pui-slider-val', valStr);
    wrapBox.appendChild(row([el('span', 'pui-field-label', o.label || ''), valPill], { justify: 'space-between' }));
    const rng = el('input', 'pui-slider-range');
    rng.type = 'range';
    rng.min = String(o.min !== undefined ? o.min : 0);
    rng.max = String(o.max !== undefined ? o.max : 100);
    rng.step = String(o.step !== undefined ? o.step : 1);
    rng.value = String(o.value !== undefined ? o.value : 0);
    if (o.disabled) rng.disabled = true;
    bindEvent(rng, 'input', () => {
      valPill.textContent = rng.value + (o.unit || '');
      if (F(o.onChange)) o.onChange(Number(rng.value));
    });
    wrapBox.appendChild(rng);
    return wrapBox;
  }

  function segmented(opts) {
    const o = opts || {};
    const box = el('div', 'pui-segmented');
    if (o.id) box._puiKey = 'seg_' + o.id;
    const options = Array.isArray(o.options) ? o.options : [];
    for (const op of options) {
      const active = String(op.value) === String(o.value);
      const b = el('button', 'pui-seg-btn' + (active ? ' is-active' : ''), op.label || op.value);
      b.type = 'button';
      bindEvent(b, 'click', () => { if (F(o.onChange)) o.onChange(String(op.value)); });
      box.appendChild(b);
    }
    return box;
  }

  function modal(opts) {
    const o = opts || {};
    if (isHeadless() || !o.open) return null;
    const bd = el('div', 'pui-modal-backdrop');
    bd._puiKey = 'pui_modal_' + (o.title || 'dlg');
    const dlg = el('div', 'pui-modal');
    if (o.width) dlg.style.maxWidth = o.width + 'px';
    const hdr = el('div', 'pui-modal-header');
    hdr.appendChild(el('span', '', o.title || ''));
    hdr.appendChild(button({ label: '✕', size: 'sm', variant: 'ghost', onClick: () => { if (F(o.onClose)) o.onClose(); } }));
    const body = el('div', 'pui-modal-body');
    appendAll(body, o.children);
    dlg.appendChild(hdr);
    dlg.appendChild(body);
    if (o.footer) {
      const ft = el('div', 'pui-modal-footer');
      appendAll(ft, o.footer);
      dlg.appendChild(ft);
    }
    bindEvent(bd, 'click', (ev) => { if (ev.target === bd && F(o.onClose)) o.onClose(); });
    bindEvent(bd, 'keydown', (ev) => { if (ev.key === 'Escape' && F(o.onClose)) o.onClose(); });
    bd.appendChild(dlg);
    return bd;
  }

  function confirmDialog(opts) {
    if (isHeadless()) return Promise.resolve(false);
    const o = typeof opts === 'string' ? { title: opts } : (opts || {});
    return new Promise((resolve) => {
      const bd = el('div', 'pui-modal-backdrop');
      const done = (ans) => {
        D.removeEventListener('keydown', onKey, true);
        if (bd.remove) bd.remove();
        resolve(ans);
      };
      const onKey = (ev) => { if (ev.key === 'Escape') done(false); };
      D.addEventListener('keydown', onKey, true);
      const dlg = el('div', 'pui-modal');
      const hdr = el('div', 'pui-modal-header', o.title || '确认操作');
      const body = el('div', 'pui-modal-body');
      if (o.message) body.appendChild(text(o.message, { muted: true }));
      const ft = el('div', 'pui-modal-footer');
      ft.appendChild(button({ label: o.cancelText || '取消', variant: 'ghost', onClick: () => done(false) }));
      ft.appendChild(button({ label: o.confirmText || '确认', variant: o.variant || 'primary', onClick: () => done(true) }));
      dlg.appendChild(hdr);
      dlg.appendChild(body);
      dlg.appendChild(ft);
      bd.appendChild(dlg);
      bd.addEventListener('click', (ev) => { if (ev.target === bd) done(false); });
      D.body.appendChild(bd);
    });
  }

  function promptDialog(opts) {
    if (isHeadless()) return Promise.resolve(null);
    const o = opts || {};
    return new Promise((resolve) => {
      const bd = el('div', 'pui-modal-backdrop');
      const inp = el('input', 'prism-input');
      inp.type = o.type || 'text';
      inp.value = o.defaultValue || '';
      inp.placeholder = o.placeholder || '';
      const done = (val) => {
        D.removeEventListener('keydown', onKey, true);
        if (bd.remove) bd.remove();
        resolve(val);
      };
      const onKey = (ev) => { if (ev.key === 'Escape') done(null); };
      D.addEventListener('keydown', onKey, true);
      inp.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') done(inp.value); });
      const dlg = el('div', 'pui-modal');
      const hdr = el('div', 'pui-modal-header', o.title || '输入');
      const body = el('div', 'pui-modal-body');
      if (o.message) body.appendChild(text(o.message, { muted: true }));
      body.appendChild(inp);
      const ft = el('div', 'pui-modal-footer');
      ft.appendChild(button({ label: o.cancelText || '取消', variant: 'ghost', onClick: () => done(null) }));
      ft.appendChild(button({ label: o.confirmText || '确定', variant: 'primary', onClick: () => done(inp.value) }));
      dlg.appendChild(hdr);
      dlg.appendChild(body);
      dlg.appendChild(ft);
      bd.appendChild(dlg);
      bd.addEventListener('click', (ev) => { if (ev.target === bd) done(null); });
      D.body.appendChild(bd);
      if (F(inp.focus)) inp.focus();
    });
  }

  function table(opts) {
    const o = opts || {};
    const tid = o.id || 'tbl';
    const cols = Array.isArray(o.columns) ? o.columns : [];
    const rawRows = Array.isArray(o.rows) ? o.rows.slice() : [];
    const sortState = _tableSort.get(tid);
    if (sortState && sortState.key) {
      const k = sortState.key;
      const dir = sortState.dir === 'desc' ? -1 : 1;
      rawRows.sort((a, b) => {
        const av = a && a[k];
        const bv = b && b[k];
        if (typeof av === 'number' && typeof bv === 'number') return (av - bv) * dir;
        return String(av ?? '').localeCompare(String(bv ?? '')) * dir;
      });
    }

    const wrapEl = el('div', 'pui-table-wrap');
    wrapEl._puiKey = 'tbl_' + tid;
    if (o.maxHeight) wrapEl.style.maxHeight = typeof o.maxHeight === 'number' ? o.maxHeight + 'px' : String(o.maxHeight);

    const tbl = el('table', 'pui-table');
    const thead = el('thead');
    const htr = el('tr');
    const rowKeys = rawRows.map((rw, idx) => F(o.getRowKey) ? o.getRowKey(rw, idx) : String(idx));

    if (o.selectable) {
      const th = el('th');
      th.style.width = '30px';
      const allCb = el('input', 'pui-check');
      allCb.type = 'checkbox';
      allCb.checked = rawRows.length > 0 && rowKeys.every((k) => o.selectedKeys && o.selectedKeys.has(k));
      bindEvent(allCb, 'change', () => {
        if (!o.selectedKeys) return;
        for (const k of rowKeys) {
          if (allCb.checked) o.selectedKeys.add(k);
          else o.selectedKeys.delete(k);
        }
        if (o.onSelectionChange) o.onSelectionChange(o.selectedKeys);
      });
      th.appendChild(allCb);
      htr.appendChild(th);
    }

    for (const col of cols) {
      const th = el('th', col.sortable ? 'is-sortable' : '');
      if (col.width) th.style.width = typeof col.width === 'number' ? col.width + 'px' : String(col.width);
      if (col.align) th.style.textAlign = col.align;
      const arrow = sortState && sortState.key === col.key ? (sortState.dir === 'asc' ? ' ▲' : ' ▼') : '';
      th.textContent = (col.title || col.key) + arrow;
      if (col.sortable) {
        bindEvent(th, 'click', () => {
          const nextDir = sortState && sortState.key === col.key && sortState.dir === 'asc' ? 'desc' : 'asc';
          _tableSort.set(tid, { key: col.key, dir: nextDir });
          sched();
        });
      }
      htr.appendChild(th);
    }
    thead.appendChild(htr);
    tbl.appendChild(thead);

    const tbody = el('tbody');
    if (!rawRows.length) {
      const tr = el('tr');
      const td = el('td', '', o.emptyText || '暂无数据');
      td.colSpan = cols.length + (o.selectable ? 1 : 0);
      td.style.textAlign = 'center';
      td.style.padding = '16px';
      tr.appendChild(td);
      tbody.appendChild(tr);
    } else {
      for (let i = 0; i < rawRows.length; i++) {
        const rw = rawRows[i];
        const rk = rowKeys[i];
        const tr = el('tr');
        tr._puiKey = rk;
        if (F(o.onRowClick)) {
          tr.style.cursor = 'pointer';
          bindEvent(tr, 'click', () => o.onRowClick(rw));
        }
        if (o.selectable) {
          const td = el('td');
          const cb = el('input', 'pui-check');
          cb.type = 'checkbox';
          cb.checked = Boolean(o.selectedKeys && o.selectedKeys.has(rk));
          bindEvent(cb, 'click', (ev) => {
            ev.stopPropagation();
            if (!o.selectedKeys) return;
            if (cb.checked) o.selectedKeys.add(rk);
            else o.selectedKeys.delete(rk);
            if (o.onSelectionChange) o.onSelectionChange(o.selectedKeys);
          });
          td.appendChild(cb);
          tr.appendChild(td);
        }
        for (const col of cols) {
          const td = el('td');
          if (col.align) td.style.textAlign = col.align;
          const cellVal = F(col.render) ? col.render(rw, i) : (rw ? rw[col.key] : '');
          appendAll(td, cellVal);
          tr.appendChild(td);
        }
        tbody.appendChild(tr);
      }
    }
    tbl.appendChild(tbody);
    wrapEl.appendChild(tbl);
    return wrapEl;
  }

  function statGrid(opts) {
    const o = opts || {};
    const items = Array.isArray(o.items) ? o.items : [];
    const g = el('div', 'pui-stat-grid');
    g.style.gridTemplateColumns = 'repeat(' + Math.max(1, Number(o.columns) || 2) + ', minmax(0, 1fr))';
    for (const it of items) {
      const c = el('div', 'pui-stat-card');
      c.appendChild(text(it.label || '', { muted: true, size: 11 }));
      const val = el('div', 'pui-stat-val', it.value !== undefined ? String(it.value) : '-');
      if (it.tone === 'accent') val.style.color = 'var(--prism-accent)';
      else if (it.tone === 'success' || it.tone === 'live') val.style.color = 'var(--prism-success)';
      else if (it.tone === 'warn') val.style.color = 'var(--prism-warn)';
      else if (it.tone === 'danger') val.style.color = 'var(--prism-danger)';
      c.appendChild(val);
      if (it.hint) c.appendChild(text(it.hint, { muted: true, size: 10.5 }));
      g.appendChild(c);
    }
    return g;
  }

  function splitPane(opts) {
    const o = opts || {};
    const wrapBox = el('div', 'pui-split-pane');
    if (o.sidebarWidth) wrapBox.style.setProperty('--pui-split-w', o.sidebarWidth + 'px');
    const side = el('div', 'pui-split-side');
    const main = el('div', 'pui-split-main');
    appendAll(side, o.sidebar);
    appendAll(main, o.content);
    wrapBox.appendChild(side);
    wrapBox.appendChild(main);
    return wrapBox;
  }

  function custom(renderFn, key) {
    const k = key !== undefined ? 'k:' + key : 'i:' + (_customIdx++);
    _customUsed.add(k);
    const prev = _customMap.get(k);
    if (prev) return prev.el;
    const host = el('div', '');
    host._puiCustom = true;
    host._puiKey = 'cus_' + k;
    let cl = null;
    if (F(renderFn)) {
      try {
        const r = renderFn(host);
        if (F(r)) cl = r;
      } catch (e) { console.error(e); }
    }
    _customMap.set(k, { el: host, cleanup: cl });
    return host;
  }

  const SANITIZE_DROP_TAGS = new Set([
    'SCRIPT', 'IFRAME', 'OBJECT', 'EMBED', 'FORM', 'STYLE', 'META', 'BASE', 'LINK', 'APPLET', 'FRAME', 'FRAMESET', 'NOSCRIPT', 'TEMPLATE'
  ]);
  const SANITIZE_ALLOWED_TAGS = new Set([
    'A', 'ABBR', 'B', 'BLOCKQUOTE', 'BR', 'CODE', 'DD', 'DEL', 'DETAILS', 'DIV', 'DL', 'DT',
    'EM', 'FIGCAPTION', 'FIGURE', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HR', 'I', 'IMG',
    'INS', 'KBD', 'LI', 'MARK', 'OL', 'P', 'PRE', 'Q', 'S', 'SAMP', 'SMALL', 'SPAN',
    'STRONG', 'SUB', 'SUMMARY', 'SUP', 'TABLE', 'TBODY', 'TD', 'TH', 'THEAD', 'TR', 'U', 'UL'
  ]);

  function isSafeSanitizedUrl(raw, allowDataImage, baseUrl) {
    const cleaned = String(raw || '').replace(/[\u0000-\u001F\u007F\s]+/g, '').trim();
    if (!cleaned) return '';
    const lower = cleaned.toLowerCase();
    if (lower.startsWith('javascript:') || lower.startsWith('vbscript:') || lower.startsWith('data:text/html') || lower.startsWith('data:application/xhtml+xml') || lower.startsWith('data:image/svg+xml')) {
      return '';
    }
    if (lower.startsWith('data:')) {
      if (allowDataImage && /^data:image\/(?:png|jpeg|jpg|gif|webp|avif);base64,[a-z0-9+/=]+$/i.test(cleaned)) {
        return cleaned;
      }
      return '';
    }
    if (cleaned.startsWith('#')) return cleaned;
    if (/^(?:https?:|mailto:)/i.test(cleaned)) return cleaned;
    if (baseUrl) {
      try {
        const resolved = new URL(String(raw).trim(), baseUrl);
        if (resolved.protocol === 'http:' || resolved.protocol === 'https:') return resolved.href;
      } catch {}
    }
    if (cleaned.startsWith('/') && !cleaned.startsWith('//')) return String(raw).trim();
    return '';
  }

  function cloneSanitizedNode(srcNode, opts) {
    if (!srcNode) return null;
    if (srcNode.nodeType === 3) {
      return D.createTextNode(srcNode.textContent || '');
    }
    if (srcNode.nodeType !== 1) return null;
    const tag = String(srcNode.tagName || '').toUpperCase();
    if (SANITIZE_DROP_TAGS.has(tag)) return null;

    if (!SANITIZE_ALLOWED_TAGS.has(tag)) {
      const frag = D.createDocumentFragment();
      const kids = srcNode.childNodes || [];
      for (let i = 0; i < kids.length; i++) {
        const cloned = cloneSanitizedNode(kids[i], opts);
        if (cloned) frag.appendChild(cloned);
      }
      return frag;
    }

    const dst = D.createElement(tag.toLowerCase());
    if (tag === 'A') {
      const safeHref = isSafeSanitizedUrl(srcNode.getAttribute && srcNode.getAttribute('href'), false, opts.baseUrl);
      if (safeHref) {
        dst.setAttribute('href', safeHref);
        dst.setAttribute('target', '_blank');
        dst.setAttribute('rel', 'noopener noreferrer');
      }
    } else if (tag === 'IMG') {
      const rawSrc = (srcNode.getAttribute && (srcNode.getAttribute('src') || srcNode.getAttribute('data-src'))) || '';
      const safeSrc = isSafeSanitizedUrl(rawSrc, true, opts.baseUrl);
      if (!safeSrc) return null;
      dst.setAttribute('src', safeSrc);
      dst.setAttribute('loading', 'lazy');
      const alt = srcNode.getAttribute && srcNode.getAttribute('alt');
      if (alt) dst.setAttribute('alt', String(alt).slice(0, 240));
    } else if (tag === 'DETAILS' && srcNode.hasAttribute && srcNode.hasAttribute('open')) {
      dst.setAttribute('open', '');
    } else if ((tag === 'TD' || tag === 'TH') && srcNode.getAttribute) {
      const cs = Number(srcNode.getAttribute('colspan'));
      const rs = Number(srcNode.getAttribute('rowspan'));
      if (Number.isFinite(cs) && cs > 1 && cs <= 20) dst.setAttribute('colspan', String(cs));
      if (Number.isFinite(rs) && rs > 1 && rs <= 20) dst.setAttribute('rowspan', String(rs));
    }

    const kids = srcNode.childNodes || [];
    for (let i = 0; i < kids.length; i++) {
      const cloned = cloneSanitizedNode(kids[i], opts);
      if (cloned) dst.appendChild(cloned);
    }
    return dst;
  }

  function sanitizedHtml(dirtyHtml, opts) {
    const o = opts && typeof opts === 'object' ? opts : {};
    const wrapEl = el('div', 'pui-sanitized');
    const raw = String(dirtyHtml ?? '');
    if (!raw.trim()) return wrapEl;
    if (typeof DOMParser === 'function') {
      try {
        const parsed = new DOMParser().parseFromString(raw, 'text/html');
        if (parsed && parsed.body) {
          const kids = parsed.body.childNodes || [];
          for (let i = 0; i < kids.length; i++) {
            const safeNode = cloneSanitizedNode(kids[i], o);
            if (safeNode) wrapEl.appendChild(safeNode);
          }
          return wrapEl;
        }
      } catch {}
    }
    wrapEl.textContent = raw.replace(/<[^>]+>/g, '');
    return wrapEl;
  }

  function renderInto(targetRoot, viewFn) {
    if (!targetRoot || !viewFn) return;
    _customUsed.clear();
    _customIdx = 0;
    const nextNodes = flattenNodes(viewFn(), []);
    patchChildren(targetRoot, nextNodes);
    for (const [k, rec] of _customMap.entries()) {
      if (!_customUsed.has(k)) {
        if (rec && F(rec.cleanup)) { try { rec.cleanup(); } catch {} }
        _customMap.delete(k);
      }
    }
  }

  function render() {
    renderInto(_root, _viewFn);
  }

  function mount(viewFn) {
    if (isHeadless()) return;
    _viewFn = viewFn;
    _mounted = true;
    const init = () => {
      _root = D.querySelector('.prism-app');
      if (!_root) {
        _root = el('div', 'prism-app');
        D.body.appendChild(_root);
      }
      render();
    };
    if (D.body) init();
    else on(window, 'DOMContentLoaded', init, { once: true });
  }

  function mountRoot(shadowRootOrEl, viewFn) {
    if (!shadowRootOrEl || !F(viewFn)) {
      return { update: () => {}, unmount: () => {}, root: null };
    }
    let container = shadowRootOrEl;
    if (shadowRootOrEl.host && typeof shadowRootOrEl.querySelector === 'function') {
      let existing = shadowRootOrEl.querySelector('.pui-shadow-root');
      if (!existing) {
        existing = el('div', 'pui-shadow-root');
        shadowRootOrEl.appendChild(existing);
      }
      container = existing;
    }
    const entry = { root: container, viewFn };
    _mountedRoots.add(entry);
    renderInto(container, viewFn);
    return {
      root: container,
      update: () => renderInto(container, viewFn),
      unmount: () => {
        _mountedRoots.delete(entry);
        try {
          if (container.replaceChildren) container.replaceChildren();
          else container.textContent = '';
        } catch {}
      },
    };
  }

  function _subscribe(cb) {
    if (!F(cb)) return () => {};
    _stateListeners.add(cb);
    return () => _stateListeners.delete(cb);
  }

  return Object.freeze({
    state,
    resetState,
    mount,
    mountRoot,
    sanitizedHtml,
    _subscribe,
    header,
    kernelGate,
    statusBar,
    toolbar,
    button,
    filterBar,
    batchBar,
    list,
    card,
    fold,
    row,
    stack,
    grid,
    text,
    badge,
    input,
    textarea,
    select,
    dropzone,
    code,
    custom,
    switch: switchControl,
    slider,
    segmented,
    confirm: confirmDialog,
    prompt: promptDialog,
    modal,
    table,
    statGrid,
    splitPane
  });
})
"""#

    static let prismPageFactoryScript: String = #"""
(function __createPrismPage(env) {
  'use strict';
  const U = env && env.prismUI;
  const pluginId = String((env && env.pluginId) || 'plugin');
  const execInMainRaw = env && typeof env.execInMainRaw === 'function' ? env.execInMainRaw : null;
  const liquidGlassCss = String((env && env.liquidGlassCss) || '');
  const D = document;
  const F = (v) => typeof v === 'function';

  let _sharedSheet = null;
  function getSharedSheet() {
    if (_sharedSheet) return _sharedSheet;
    if (typeof CSSStyleSheet === 'function' && 'adoptedStyleSheets' in D) {
      try {
        const s = new CSSStyleSheet();
        s.replaceSync(liquidGlassCss);
        _sharedSheet = s;
        return s;
      } catch {}
    }
    return null;
  }

  let _pageRuleSheet = null;
  const _layoutRuleProviders = [];
  const _filterStyleRules = new Map();

  function syncDocumentAdoptedSheet() {
    const chunks = [];
    for (const fn of _layoutRuleProviders) {
      try {
        const rules = fn();
        if (!Array.isArray(rules)) continue;
        for (const r of rules) {
          if (!r || !r.selector || !r.styles || typeof r.styles !== 'object') continue;
          const decls = [];
          for (const [k, v] of Object.entries(r.styles)) {
            if (v === undefined || v === null || v === false) continue;
            const prop = k.replace(/[A-Z]/g, (m) => '-' + m.toLowerCase());
            decls.push(prop + ':' + String(v));
          }
          if (decls.length > 0) chunks.push(r.selector + '{' + decls.join(';') + '}');
        }
      } catch {}
    }
    for (const css of _filterStyleRules.values()) {
      if (css) chunks.push(css);
    }
    const text = chunks.join('\n');
    if (typeof CSSStyleSheet === 'function' && 'adoptedStyleSheets' in D) {
      try {
        if (!_pageRuleSheet) {
          _pageRuleSheet = new CSSStyleSheet();
          D.adoptedStyleSheets = [...D.adoptedStyleSheets, _pageRuleSheet];
        }
        _pageRuleSheet.replaceSync(text);
      } catch {}
    }
  }

  // Dark / Light theme auto-detection
  const _themeTargets = new Set();
  function detectPageTheme() {
    try {
      const html = D.documentElement;
      const body = D.body;
      const cls = ((html && html.className) || '') + ' ' + ((body && body.className) || '');
      const attrTheme = (
        (html && (html.getAttribute('data-theme') || html.getAttribute('data-color-mode') || html.getAttribute('data-bs-theme'))) ||
        (body && (body.getAttribute('data-theme') || body.getAttribute('data-color-mode'))) ||
        ''
      ).toLowerCase();
      if (attrTheme === 'dark' || /\b(?:dark|dark-layout|dark-mode|theme-dark|night)\b/i.test(cls)) {
        return 'dark';
      }
      if (attrTheme === 'light' || /\b(?:light-layout|light-mode|theme-light)\b/i.test(cls)) {
        return 'light';
      }
      if (body && typeof getComputedStyle === 'function') {
        const bg = getComputedStyle(body).backgroundColor || '';
        const m = bg.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)(?:,\s*([\d.]+))?\)/);
        if (m && (m[4] === undefined || Number(m[4]) > 0.2)) {
          const lum = 0.2126 * Number(m[1]) + 0.7152 * Number(m[2]) + 0.0722 * Number(m[3]);
          return lum < 128 ? 'dark' : 'light';
        }
      }
      if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
        return window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
      }
    } catch {}
    return 'light';
  }

  let _currentTheme = detectPageTheme();
  function syncAllThemes() {
    const next = detectPageTheme();
    if (next === _currentTheme) return;
    _currentTheme = next;
    for (const target of Array.from(_themeTargets)) {
      if (target && target.isConnected !== false) {
        target.setAttribute('data-prism-theme', next);
      } else {
        _themeTargets.delete(target);
      }
    }
  }

  try {
    if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
      const mq = window.matchMedia('(prefers-color-scheme: dark)');
      if (typeof mq.addEventListener === 'function') mq.addEventListener('change', syncAllThemes);
    }
  } catch {}

  // Our own injected nodes are tracked by identity, never by a DOM attribute.
  const _glassNodes = new WeakSet();

  function createClosedGlassHost(tag, displayStyle) {
    const host = D.createElement(tag || 'div');
    _glassNodes.add(host);
    host.style.cssText = 'all:initial;display:' + (displayStyle || 'block') + ';';
    const shadow = host.attachShadow({ mode: 'closed' });
    const sheet = getSharedSheet();
    if (sheet && 'adoptedStyleSheets' in shadow) {
      shadow.adoptedStyleSheets = [sheet];
    }
    const root = D.createElement('div');
    root.className = 'pui-shadow-root';
    root.setAttribute('data-prism-theme', _currentTheme);
    shadow.appendChild(root);
    _themeTargets.add(root);
    return { host, shadow, root };
  }

  function isGlassNode(n) {
    if (!n || n.nodeType !== 1) return false;
    return _glassNodes.has(n);
  }

  // Shared debounced MutationObserver & refresh loop
  const _refreshHandlers = new Set();
  const _domChangeCallbacks = new Set();
  let _refreshTimer = null;
  let _observerStarted = false;

  function runAllRefresh() {
    _refreshTimer = null;
    syncAllThemes();
    syncDocumentAdoptedSheet();
    for (const fn of Array.from(_refreshHandlers)) {
      try { fn(); } catch (e) { console.error('[prismPage]', e); }
    }
    for (const cb of Array.from(_domChangeCallbacks)) {
      try { cb(); } catch {}
    }
  }

  function scheduleRefresh() {
    if (_refreshTimer) return;
    _refreshTimer = setTimeout(runAllRefresh, 60);
  }

  function ensureObserver() {
    if (_observerStarted) return;
    _observerStarted = true;
    if (U && F(U._subscribe)) {
      U._subscribe(scheduleRefresh);
    }
    const attachMo = () => {
      const target = D.body || D.documentElement;
      if (!target || typeof MutationObserver !== 'function') return;
      const mo = new MutationObserver((muts) => {
        let relevant = false;
        for (let i = 0; i < muts.length; i++) {
          const mut = muts[i];
          if (mut.type === 'attributes') {
            if (mut.target === D.documentElement || mut.target === D.body) {
              syncAllThemes();
            }
            continue;
          }
          if (isGlassNode(mut.target)) continue;
          let onlyGlass = true;
          for (let j = 0; j < mut.addedNodes.length; j++) {
            if (!isGlassNode(mut.addedNodes[j])) { onlyGlass = false; break; }
          }
          if (onlyGlass && mut.addedNodes.length > 0 && mut.removedNodes.length === 0) continue;
          relevant = true;
          break;
        }
        if (relevant) scheduleRefresh();
      });
      mo.observe(target, { childList: true, subtree: true });
      if (D.documentElement) {
        mo.observe(D.documentElement, { attributes: true, attributeFilter: ['class', 'data-theme', 'data-color-mode', 'data-bs-theme'] });
      }
      if (D.body && D.body !== D.documentElement) {
        mo.observe(D.body, { attributes: true, attributeFilter: ['class', 'data-theme', 'data-color-mode'] });
      }
    };
    if (D.body) attachMo();
    else if (typeof window !== 'undefined') window.addEventListener('DOMContentLoaded', attachMo, { once: true });
  }

  function insertAtPosition(anchor, node, pos) {
    if (!anchor || !node) return;
    const p = pos || 'append';
    if (p === 'before') anchor.parentNode && anchor.parentNode.insertBefore(node, anchor);
    else if (p === 'after') anchor.parentNode && anchor.parentNode.insertBefore(node, anchor.nextSibling);
    else if (p === 'prepend') anchor.insertBefore(node, anchor.firstChild);
    else anchor.appendChild(node);
  }

  function makeElementCtx(el) {
    return {
      el,
      query: (sub) => (sub ? el.querySelector(sub) : el),
      text: (sub) => {
        const target = sub ? el.querySelector(sub) : el;
        return target && target.textContent ? target.textContent.trim() : '';
      },
      attr: (sub, name) => {
        const target = name ? (sub ? el.querySelector(sub) : el) : el;
        const attrName = name || sub;
        return target && attrName && target.getAttribute ? (target.getAttribute(attrName) || '') : '';
      },
      number: (sub) => {
        const target = sub ? el.querySelector(sub) : el;
        const raw = target && target.textContent ? target.textContent : '';
        return Number(raw.replace(/[^\d.-]/g, '')) || 0;
      },
      href: (sub) => {
        const target = sub ? el.querySelector(sub) : el;
        return (target && (target.href || (target.getAttribute && target.getAttribute('href')))) || '';
      },
    };
  }

  // 1. prismPage.inline(options)
  function inline(opts) {
    const o = opts || {};
    if (!o.selector || !F(o.render)) return { destroy: () => {}, refresh: () => {} };
    ensureObserver();
    const mountedMap = new WeakMap();
    const trackedEls = new Set();

    const sync = () => {
      for (const el of Array.from(trackedEls)) {
        if (!el || !el.isConnected) {
          const rec = mountedMap.get(el);
          if (rec) {
            rec.handle.unmount();
            rec.host.remove();
            mountedMap.delete(el);
          }
          trackedEls.delete(el);
        }
      }
      const list = D.querySelectorAll(o.selector);
      for (let i = 0; i < list.length; i++) {
        const el = list[i];
        const ctx = makeElementCtx(el);
        const allow = !F(o.when) || Boolean(o.when(ctx));
        const anchor = o.anchor ? el.querySelector(o.anchor) : el;
        const existing = mountedMap.get(el);

        if (!allow || !anchor) {
          if (existing) {
            existing.handle.unmount();
            existing.host.remove();
            mountedMap.delete(el);
            trackedEls.delete(el);
          }
          continue;
        }

        if (existing) {
          existing.handle.update();
          continue;
        }

        const initialVNode = o.render(ctx);
        if (!initialVNode || (Array.isArray(initialVNode) && initialVNode.filter(Boolean).length === 0)) {
          continue;
        }

        const { host, root } = createClosedGlassHost('span', 'inline-flex');
        const inner = D.createElement('span');
        inner.className = 'pui-inline-wrap';
        root.appendChild(inner);
        insertAtPosition(anchor, host, o.position || 'append');
        const handle = U.mountRoot(inner, () => {
          const out = o.render(makeElementCtx(el));
          return out || [];
        });
        mountedMap.set(el, { host, handle });
        trackedEls.add(el);
      }
    };

    _refreshHandlers.add(sync);
    sync();
    return {
      refresh: sync,
      destroy: () => {
        _refreshHandlers.delete(sync);
        for (const el of Array.from(trackedEls)) {
          const rec = mountedMap.get(el);
          if (rec) {
            rec.handle.unmount();
            rec.host.remove();
            mountedMap.delete(el);
          }
        }
        trackedEls.clear();
      },
    };
  }

  // 2. prismPage.slot(options)
  function slot(opts) {
    const o = opts || {};
    const targetSpec = o.target || o.anchor;
    if (!targetSpec || !F(o.render)) return { destroy: () => {}, refresh: () => {} };
    ensureObserver();
    let mounted = null;

    const resolveTarget = () => (F(targetSpec) ? targetSpec() : D.querySelector(targetSpec));

    const sync = () => {
      const targetEl = resolveTarget();
      const allow = Boolean(targetEl) && (!F(o.when) || Boolean(o.when()));
      if (!allow) {
        if (mounted) {
          mounted.handle.unmount();
          mounted.host.remove();
          mounted = null;
        }
        return;
      }
      if (mounted) {
        if (!mounted.host.isConnected) {
          insertAtPosition(targetEl, mounted.host, o.position || 'after');
        }
        mounted.handle.update();
        return;
      }
      const { host, root } = createClosedGlassHost('div', 'block');
      const bar = D.createElement('div');
      bar.className = 'pui-slot-bar';
      root.appendChild(bar);
      insertAtPosition(targetEl, host, o.position || 'after');
      const handle = U.mountRoot(bar, () => o.render({ refresh: sync }) || []);
      mounted = { host, handle };
    };

    _refreshHandlers.add(sync);
    sync();
    return {
      refresh: sync,
      destroy: () => {
        _refreshHandlers.delete(sync);
        if (mounted) {
          mounted.handle.unmount();
          mounted.host.remove();
          mounted = null;
        }
      },
    };
  }

  // 3. prismPage.float(options)
  function floatWidget(opts) {
    const o = opts || {};
    ensureObserver();
    const state = { open: false, payload: undefined };
    let mounted = null;
    let escBound = false;

    const focusFirstInput = () => {
      if (!mounted) return;
      setTimeout(() => {
        try {
          const inp = mounted.root.querySelector('textarea, input');
          if (inp && F(inp.focus)) inp.focus();
        } catch {}
      }, 20);
    };

    const ctl = {
      open: (payload) => {
        state.open = true;
        if (payload !== undefined) state.payload = payload;
        if (F(o.onOpen)) {
          try { o.onOpen(payload, ctl); } catch {}
        }
        sync();
        focusFirstInput();
      },
      close: () => {
        if (!state.open) return;
        state.open = false;
        if (F(o.onClose)) {
          try { o.onClose(ctl); } catch {}
        }
        sync();
      },
      toggle: () => {
        if (state.open) ctl.close();
        else ctl.open();
      },
      isOpen: () => state.open,
      getPayload: () => state.payload,
      refresh: () => sync(),
      destroy: () => {
        _refreshHandlers.delete(sync);
        if (escBound) {
          D.removeEventListener('keydown', onEsc, true);
          escBound = false;
        }
        if (mounted) {
          mounted.handle.unmount();
          mounted.host.remove();
          mounted = null;
        }
      },
    };

    const onEsc = (ev) => {
      if (state.open && ev.key === 'Escape') {
        ev.stopPropagation();
        ctl.close();
      }
    };

    const sync = () => {
      const allow = !F(o.when) || Boolean(o.when());
      if (!allow) {
        if (mounted) {
          mounted.handle.unmount();
          mounted.host.remove();
          mounted = null;
        }
        return;
      }
      if (!mounted) {
        if (!D.body) return;
        const { host, root } = createClosedGlassHost('div', 'block');
        D.body.appendChild(host);
        if (!escBound) {
          D.addEventListener('keydown', onEsc, true);
          escBound = true;
        }
        const pos = o.position === 'bottom-left' ? 'left' : 'right';
        const bottomPx = (o.offset && o.offset.bottom) || 96;
        const sidePx = (o.offset && (o.offset.right ?? o.offset.left)) || 22;

        const handle = U.mountRoot(root, () => {
          const nodes = [];
          const trig = o.trigger || {};
          const fab = U.button({
            label: (trig.icon ? trig.icon + ' ' : '') + (trig.label || '助手'),
            variant: 'primary',
            onClick: () => ctl.toggle(),
          });
          fab.className = 'pui-fab';
          fab.style.bottom = bottomPx + 'px';
          fab.style[pos] = sidePx + 'px';
          nodes.push(fab);

          if (state.open) {
            const dr = D.createElement('div');
            dr.className = 'pui-drawer';
            dr.style.bottom = (bottomPx + 50) + 'px';
            dr.style[pos] = sidePx + 'px';
            dr.addEventListener('keydown', (e) => {
              if (e.key === 'Escape') { e.stopPropagation(); ctl.close(); }
              else if ((e.ctrlKey || e.metaKey) && e.key === 'Enter' && F(o.onSubmit)) {
                e.preventDefault();
                o.onSubmit(ctl);
              }
            });
            const hdr = U.row([
              U.text(o.title || trig.label || '快捷面板', { weight: 700, size: 13 }),
              U.button({ label: '✕', size: 'sm', variant: 'ghost', onClick: () => ctl.close() }),
            ], { justify: 'space-between' });
            dr.appendChild(hdr);
            if (F(o.render)) {
              const bodyNodes = o.render(ctl);
              const arr = Array.isArray(bodyNodes) ? bodyNodes : [bodyNodes];
              for (const n of arr) if (n) dr.appendChild(n);
            }
            nodes.push(dr);
          }
          return nodes;
        });
        mounted = { host, root, handle };
      } else {
        mounted.handle.update();
      }
    };

    _refreshHandlers.add(sync);
    sync();
    return ctl;
  }

  // 4. prismPage.modal (open / prompt / confirm)
  const modalApi = {
    open(opts) {
      const o = opts || {};
      const { host, root } = createClosedGlassHost('div', 'block');
      if (D.body) D.body.appendChild(host);
      let currentTitle = o.title || '';
      let closed = false;
      let handle = null;

      const close = () => {
        if (closed) return;
        closed = true;
        D.removeEventListener('keydown', onKey, true);
        if (handle) handle.unmount();
        host.remove();
        if (F(o.onClose)) { try { o.onClose(); } catch {} }
      };
      const onKey = (ev) => {
        if (ev.key === 'Escape') { ev.stopPropagation(); close(); }
      };
      D.addEventListener('keydown', onKey, true);

      const ctl = {
        close,
        update: () => { if (handle && !closed) handle.update(); },
        setTitle: (t) => { currentTitle = String(t || ''); ctl.update(); },
      };

      handle = U.mountRoot(root, () => {
        const bd = D.createElement('div');
        bd.className = 'pui-modal-backdrop';
        bd.style.zIndex = '2147483645';
        bd.addEventListener('click', (ev) => { if (ev.target === bd) close(); });

        const dlg = D.createElement('div');
        dlg.className = 'pui-modal';
        if (o.width) dlg.style.maxWidth = typeof o.width === 'number' ? o.width + 'px' : String(o.width);

        const hdr = D.createElement('div');
        hdr.className = 'pui-modal-header';
        const ttl = D.createElement('span');
        ttl.textContent = currentTitle;
        hdr.appendChild(ttl);
        hdr.appendChild(U.button({ label: '✕', size: 'sm', variant: 'ghost', onClick: close }));

        const body = D.createElement('div');
        body.className = 'pui-modal-body';
        const rendered = F(o.render) ? o.render(ctl) : o.children;
        const arr = Array.isArray(rendered) ? rendered : [rendered];
        for (const n of arr) if (n) body.appendChild(n);

        dlg.appendChild(hdr);
        dlg.appendChild(body);
        if (o.footer) {
          const ft = D.createElement('div');
          ft.className = 'pui-modal-footer';
          const fArr = Array.isArray(F(o.footer) ? o.footer(ctl) : o.footer)
            ? (F(o.footer) ? o.footer(ctl) : o.footer)
            : [F(o.footer) ? o.footer(ctl) : o.footer];
          for (const n of fArr) if (n) ft.appendChild(n);
          dlg.appendChild(ft);
        }
        bd.appendChild(dlg);
        return bd;
      });
      return ctl;
    },

    prompt(opts) {
      const o = typeof opts === 'string' ? { title: opts } : (opts || {});
      return new Promise((resolve) => {
        let settled = false;
        let val = o.defaultValue !== undefined ? String(o.defaultValue) : '';
        const fieldValues = {};
        if (Array.isArray(o.fields)) {
          for (const f of o.fields) {
            fieldValues[f.key] = f.defaultValue !== undefined ? String(f.defaultValue) : '';
          }
        }
        const finish = (ans) => {
          if (settled) return;
          settled = true;
          ctl.close();
          resolve(ans);
        };
        const ctl = modalApi.open({
          title: o.title || '输入',
          width: o.width || 420,
          onClose: () => { if (!settled) { settled = true; resolve(null); } },
          render: () => {
            const kids = [];
            if (o.message) kids.push(U.text(o.message, { muted: true, size: 12 }));
            if (Array.isArray(o.fields) && o.fields.length > 0) {
              for (const f of o.fields) {
                if (f.type === 'select' && Array.isArray(f.options)) {
                  kids.push(U.select({
                    id: 'mp_' + f.key,
                    label: f.label,
                    value: fieldValues[f.key],
                    options: f.options,
                    onChange: (v) => { fieldValues[f.key] = v; },
                  }));
                } else {
                  kids.push(U.input({
                    id: 'mp_' + f.key,
                    label: f.label,
                    value: fieldValues[f.key],
                    placeholder: f.placeholder || '',
                    onInput: (v) => { fieldValues[f.key] = v; },
                    onEnter: () => finish({ values: Object.assign({}, fieldValues), action: 'confirm' }),
                  }));
                }
              }
            } else {
              kids.push(U.input({
                id: 'mp_single',
                value: val,
                placeholder: o.placeholder || '',
                onInput: (v) => { val = v; },
                onEnter: () => finish(val),
              }));
            }
            return U.stack(kids);
          },
          footer: () => {
            const btns = [
              U.button({ label: o.cancelText || '取消', variant: 'ghost', onClick: () => finish(null) }),
            ];
            if (Array.isArray(o.extraActions)) {
              for (const act of o.extraActions) {
                btns.push(U.button({
                  label: act.label,
                  variant: act.variant || 'danger',
                  onClick: () => finish(
                    Array.isArray(o.fields)
                      ? { values: Object.assign({}, fieldValues), action: act.id }
                      : { value: val, action: act.id },
                  ),
                }));
              }
            }
            btns.push(U.button({
              label: o.confirmText || '确定',
              variant: 'primary',
              onClick: () => finish(
                Array.isArray(o.fields)
                  ? { values: Object.assign({}, fieldValues), action: 'confirm' }
                  : val,
              ),
            }));
            return btns;
          },
        });
      });
    },

    confirm(opts) {
      const o = typeof opts === 'string' ? { title: opts } : (opts || {});
      return new Promise((resolve) => {
        let settled = false;
        const finish = (ans) => {
          if (settled) return;
          settled = true;
          ctl.close();
          resolve(ans);
        };
        const ctl = modalApi.open({
          title: o.title || '确认操作',
          width: 380,
          onClose: () => { if (!settled) { settled = true; resolve(false); } },
          render: () => (o.message ? U.text(o.message, { muted: true }) : []),
          footer: () => [
            U.button({ label: o.cancelText || '取消', variant: 'ghost', onClick: () => finish(false) }),
            U.button({ label: o.confirmText || '确认', variant: o.variant || 'primary', onClick: () => finish(true) }),
          ],
        });
      });
    },
  };

  // 5. prismPage.lightbox
  const lightboxApi = {
    bind(opts) {
      const o = opts || {};
      if (!o.selector) return () => {};
      const minSize = typeof o.minSize === 'number' ? o.minSize : 40;
      const onClick = (e) => {
        if (F(o.enabled) && !o.enabled()) return;
        const target = e.target;
        const img = target && target.closest ? target.closest(o.selector) : null;
        if (!img || !img.src) return;
        if (o.excludeSelector && img.matches && img.matches(o.excludeSelector)) return;
        if (img.naturalWidth && img.naturalWidth < minSize) return;
        e.preventDefault();
        e.stopPropagation();

        const { host, root } = createClosedGlassHost('div', 'block');
        if (D.body) D.body.appendChild(host);
        let scale = 1;
        let panX = 0;
        let panY = 0;
        let dragging = false;
        let startX = 0;
        let startY = 0;
        let imgEl = null;

        const applyTransform = () => {
          if (imgEl) imgEl.style.transform = 'translate(' + panX + 'px,' + panY + 'px) scale(' + scale.toFixed(2) + ')';
        };
        const close = () => {
          D.removeEventListener('keydown', onKey, true);
          D.removeEventListener('pointermove', onMove);
          D.removeEventListener('pointerup', onUp);
          host.remove();
        };
        const onKey = (ke) => { if (ke.key === 'Escape') { ke.stopPropagation(); close(); } };
        const onMove = (pe) => {
          if (!dragging) return;
          panX += pe.clientX - startX;
          panY += pe.clientY - startY;
          startX = pe.clientX;
          startY = pe.clientY;
          applyTransform();
        };
        const onUp = () => {
          dragging = false;
          if (imgEl) imgEl.classList.remove('is-dragging');
        };
        D.addEventListener('keydown', onKey, true);
        D.addEventListener('pointermove', onMove);
        D.addEventListener('pointerup', onUp);

        const bd = D.createElement('div');
        bd.className = 'pui-lightbox-backdrop';
        bd.addEventListener('wheel', (we) => {
          we.preventDefault();
          scale = Math.max(0.3, Math.min(4, scale + (we.deltaY < 0 ? 0.15 : -0.15)));
          applyTransform();
        }, { passive: false });

        const stage = D.createElement('div');
        stage.className = 'pui-lightbox-stage';
        stage.addEventListener('click', (ce) => { if (ce.target === stage) close(); });

        imgEl = D.createElement('img');
        imgEl.className = 'pui-lightbox-img';
        imgEl.src = img.src;
        imgEl.alt = img.alt || 'preview';
        imgEl.draggable = false;
        imgEl.addEventListener('pointerdown', (pe) => {
          pe.preventDefault();
          dragging = true;
          startX = pe.clientX;
          startY = pe.clientY;
          imgEl.classList.add('is-dragging');
        });
        stage.appendChild(imgEl);

        const bar = D.createElement('div');
        bar.className = 'pui-lightbox-bar';
        bar.appendChild(U.button({ label: '放大 +', size: 'sm', onClick: () => { scale = Math.min(4, scale + 0.25); applyTransform(); } }));
        bar.appendChild(U.button({ label: '缩小 -', size: 'sm', onClick: () => { scale = Math.max(0.3, scale - 0.25); applyTransform(); } }));
        bar.appendChild(U.button({ label: '1:1', size: 'sm', onClick: () => { scale = 1; panX = 0; panY = 0; applyTransform(); } }));
        bar.appendChild(U.button({ label: '原图 ↗', size: 'sm', onClick: () => window.open(img.src, '_blank', 'noopener,noreferrer') }));
        bar.appendChild(U.button({ label: '关闭 (Esc)', size: 'sm', variant: 'primary', onClick: close }));

        bd.appendChild(stage);
        bd.appendChild(bar);
        root.appendChild(bd);
      };
      D.addEventListener('click', onClick, true);
      return () => D.removeEventListener('click', onClick, true);
    },
  };

  // 6. prismPage.layoutRules(getRulesFn)
  function layoutRules(arg) {
    const getRulesFn = F(arg) ? arg : (arg && typeof arg === 'object' && typeof arg.css === 'string' ? () => arg.css : null);
    if (!getRulesFn) {
      const noop = () => {};
      noop.remove = noop;
      return noop;
    }
    ensureObserver();
    _layoutRuleProviders.push(getRulesFn);
    syncDocumentAdoptedSheet();
    const unsub = () => {
      const idx = _layoutRuleProviders.indexOf(getRulesFn);
      if (idx >= 0) _layoutRuleProviders.splice(idx, 1);
      syncDocumentAdoptedSheet();
    };
    unsub.remove = unsub;
    return unsub;
  }

  // 7. prismPage.filterItems(options)
  // Per-document random attribute names: no stable, attributable markers in the page DOM.
  const _attrSeed = Math.random().toString(36).slice(2, 8);
  const _A_HIDDEN = 'data-h' + _attrSeed;
  const _A_HL = 'data-l' + _attrSeed;
  const _A_DIM = 'data-d' + _attrSeed;
  function filterItems(opts) {
    const o = opts || {};
    if (!o.selector || !F(o.match)) return { destroy: () => {}, refresh: () => {} };
    ensureObserver();
    const fid = String(o.id || 'default');
    const collapseBars = new WeakMap();
    const tempExpanded = new WeakSet();
    const trackedEls = new Set();

    _filterStyleRules.set(fid, [
      '[' + _A_HIDDEN + '="1"]{display:none!important;}',
      '[' + _A_HL + '="1"]{border-left:3px solid #6366f1!important;background:rgba(99,102,241,0.10)!important;}',
      '[' + _A_DIM + '="1"]{opacity:0.56!important;}',
    ].join('\n'));
    syncDocumentAdoptedSheet();

    const clearCollapse = (el) => {
      const bar = collapseBars.get(el);
      if (bar) {
        bar.handle.unmount();
        bar.host.remove();
        collapseBars.delete(el);
      }
    };

    const sync = () => {
      const rootEl = o.container ? (F(o.container) ? o.container() : D.querySelector(o.container)) : D;
      if (!rootEl) return;
      const items = rootEl.querySelectorAll(o.selector);
      let hiddenCount = 0;
      let collapsedCount = 0;
      let matchedCount = 0;

      for (const el of Array.from(trackedEls)) {
        if (!el.isConnected) {
          clearCollapse(el);
          trackedEls.delete(el);
        }
      }

      for (let i = 0; i < items.length; i++) {
        const el = items[i];
        trackedEls.add(el);
        const res = o.match(makeElementCtx(el)) || {};
        const action = res.action || 'show';

        if (res.dim) el.setAttribute(_A_DIM, '1');
        else el.removeAttribute(_A_DIM);

        if (res.highlight) el.setAttribute(_A_HL, '1');
        else el.removeAttribute(_A_HL);

        if (action === 'hide') {
          clearCollapse(el);
          el.setAttribute(_A_HIDDEN, '1');
          hiddenCount += 1;
          matchedCount += 1;
        } else if (action === 'collapse') {
          matchedCount += 1;
          if (tempExpanded.has(el)) {
            clearCollapse(el);
            el.removeAttribute(_A_HIDDEN);
            continue;
          }
          el.setAttribute(_A_HIDDEN, '1');
          hiddenCount += 1;
          collapsedCount += 1;
          if (!collapseBars.has(el)) {
            const { host, root } = createClosedGlassHost('div', 'block');
            const bar = D.createElement('div');
            bar.className = 'pui-collapse-bar';
            root.appendChild(bar);
            el.parentNode && el.parentNode.insertBefore(host, el);
            const reasonText = res.reason ? String(res.reason) : '已过滤';
            const handle = U.mountRoot(bar, () => [
              U.text('🚫 已折叠 (' + reasonText + ')', { muted: true, size: 12 }),
              U.button({
                label: '临时展开',
                size: 'sm',
                variant: 'ghost',
                onClick: () => {
                  tempExpanded.add(el);
                  el.removeAttribute(_A_HIDDEN);
                  clearCollapse(el);
                },
              }),
            ]);
            collapseBars.set(el, { host, handle });
          }
        } else {
          clearCollapse(el);
          el.removeAttribute(_A_HIDDEN);
        }
      }

      if (F(o.onStats)) {
        try { o.onStats({ hiddenCount, collapsedCount, matchedCount }); } catch {}
      }
    };

    _refreshHandlers.add(sync);
    sync();
    return {
      refresh: sync,
      destroy: () => {
        _refreshHandlers.delete(sync);
        _filterStyleRules.delete(fid);
        syncDocumentAdoptedSheet();
        for (const el of Array.from(trackedEls)) {
          clearCollapse(el);
          el.removeAttribute(_A_HIDDEN);
          el.removeAttribute(_A_HL);
          el.removeAttribute(_A_DIM);
        }
        trackedEls.clear();
      },
    };
  }

  // 8. prismPage.infiniteScroll(options)
  function infiniteScroll(opts) {
    const o = opts || {};
    ensureObserver();
    const maxPages = typeof o.maxPages === 'number' ? o.maxPages : 15;
    const cooldownMs = typeof o.cooldownMs === 'number' ? o.cooldownMs : 1200;
    const loadedUrls = new Set([location.href.split('#')[0]]);
    let pageCount = 0;
    let busy = false;
    let lastAt = 0;
    let nextUrl = null;
    let sentinelHost = null;
    let buttonHost = null;
    let buttonHandle = null;
    let io = null;

    const getContainer = () => (F(o.container) ? o.container() : D.querySelector(o.container));
    const resolveNextUrl = (doc) => {
      const a = (doc || D).querySelector(o.nextUrlSelector);
      const raw = a && a.getAttribute && a.getAttribute('href');
      if (!raw) return null;
      try { return new URL(raw, location.origin).href; } catch { return null; }
    };

    const loadNext = async () => {
      if (F(o.enabled) && !o.enabled()) return false;
      if (busy || pageCount >= maxPages) return false;
      const now = Date.now();
      if (o.mode !== 'button' && now - lastAt < cooldownMs) return false;

      if (!nextUrl) nextUrl = resolveNextUrl(D);
      const targetUrl = nextUrl;
      if (!targetUrl || loadedUrls.has(targetUrl.split('#')[0])) return false;

      const cont = getContainer();
      if (!cont) return false;

      busy = true;
      lastAt = now;
      if (buttonHandle) buttonHandle.update();
      try {
        const res = await fetch(targetUrl, { credentials: 'include' });
        const html = await res.text();
        const doc = new DOMParser().parseFromString(html, 'text/html');
        const fetchedCont = F(o.container) ? null : doc.querySelector(o.container);
        const newItems = Array.from((fetchedCont || doc).querySelectorAll(o.itemSelector))
          .filter((n) => !F(o.filterFetchedItem) || o.filterFetchedItem(n));

        if (newItems.length === 0) {
          nextUrl = null;
          return false;
        }
        loadedUrls.add(targetUrl.split('#')[0]);
        pageCount += 1;

        const existingKeys = new Set();
        if (F(o.getItemKey)) {
          const curItems = cont.querySelectorAll(o.itemSelector);
          for (let i = 0; i < curItems.length; i++) {
            const k = o.getItemKey(curItems[i]);
            if (k) existingKeys.add(k);
          }
        }

        const { host: divHost, root: divRoot } = createClosedGlassHost('div', 'block');
        const divBar = D.createElement('div');
        divBar.className = 'pui-page-divider';
        divBar.textContent = F(o.dividerText)
          ? o.dividerText({ page: pageCount + 1, url: targetUrl })
          : '— 第 ' + (pageCount + 1) + ' 页 —';
        divRoot.appendChild(divBar);

        if (o.insertAfter === 'lastItem') {
          const curItems = Array.from(cont.querySelectorAll(o.itemSelector));
          let cursor = curItems[curItems.length - 1] || cont.lastElementChild;
          if (cursor && cursor.parentNode) {
            cursor.parentNode.insertBefore(divHost, cursor.nextSibling);
            cursor = divHost;
            for (const ni of newItems) {
              const k = F(o.getItemKey) ? o.getItemKey(ni) : null;
              if (k && existingKeys.has(k)) continue;
              const imported = D.importNode(ni, true);
              cursor.parentNode.insertBefore(imported, cursor.nextSibling);
              cursor = imported;
            }
          }
        } else {
          cont.appendChild(divHost);
          for (const ni of newItems) {
            const k = F(o.getItemKey) ? o.getItemKey(ni) : null;
            if (k && existingKeys.has(k)) continue;
            cont.appendChild(D.importNode(ni, true));
          }
        }

        nextUrl = resolveNextUrl(doc);
        if (F(o.onPageLoaded)) {
          try { o.onPageLoaded({ page: pageCount + 1, url: targetUrl, count: newItems.length }); } catch {}
        }
        scheduleRefresh();
        return true;
      } catch {
        return false;
      } finally {
        busy = false;
        if (buttonHandle) buttonHandle.update();
      }
    };

    const sync = () => {
      const enabled = !F(o.enabled) || Boolean(o.enabled());
      const cont = getContainer();
      if (!enabled || !cont) {
        if (buttonHost) { buttonHandle && buttonHandle.unmount(); buttonHost.remove(); buttonHost = null; buttonHandle = null; }
        if (sentinelHost) { io && io.disconnect(); sentinelHost.remove(); sentinelHost = null; io = null; }
        return;
      }
      if (!nextUrl) nextUrl = resolveNextUrl(D);

      if (o.mode === 'button') {
        if (!nextUrl) {
          if (buttonHost) { buttonHandle && buttonHandle.unmount(); buttonHost.remove(); buttonHost = null; buttonHandle = null; }
          return;
        }
        if (!buttonHost) {
          const anchor = o.buttonTarget ? D.querySelector(o.buttonTarget) : cont;
          if (!anchor) return;
          const { host, root } = createClosedGlassHost('div', 'block');
          host.style.margin = '12px auto';
          insertAtPosition(anchor, host, o.buttonTarget ? 'before' : 'after');
          buttonHost = host;
          buttonHandle = U.mountRoot(root, () => U.row([
            U.button({
              label: busy ? (o.loadingLabel || '加载中...') : (o.buttonLabel || '⬇ 加载下一页'),
              variant: 'primary',
              loading: busy,
              disabled: busy,
              onClick: loadNext,
            }),
          ], { justify: 'center' }));
        } else {
          buttonHandle.update();
        }
      } else {
        if (!sentinelHost && typeof IntersectionObserver === 'function') {
          const sentinel = D.createElement('div');
          _glassNodes.add(sentinel);
          sentinel.style.cssText = 'height:8px;width:100%;pointer-events:none;';
          insertAtPosition(cont, sentinel, 'after');
          sentinelHost = sentinel;
          io = new IntersectionObserver((entries) => {
            if (entries.some((e) => e.isIntersecting)) void loadNext();
          }, { rootMargin: o.rootMargin || '260px' });
          io.observe(sentinel);
        }
      }
    };

    _refreshHandlers.add(sync);
    sync();
    return {
      loadNext,
      refresh: sync,
      destroy: () => {
        _refreshHandlers.delete(sync);
        if (io) io.disconnect();
        if (sentinelHost) sentinelHost.remove();
        if (buttonHost) { buttonHandle && buttonHandle.unmount(); buttonHost.remove(); }
      },
    };
  }

  // 9. prismPage.rewriteLinks(options)
  function rewriteLinks(opts) {
    const o = opts || {};
    if (!o.selector || !F(o.transform)) return () => {};
    ensureObserver();
    const done = new WeakSet();
    const sync = () => {
      if (F(o.enabled) && !o.enabled()) return;
      const links = D.querySelectorAll(o.selector);
      for (let i = 0; i < links.length; i++) {
        const a = links[i];
        if (done.has(a)) continue;
        done.add(a);
        try {
          const next = o.transform(a.href, a);
          if (typeof next === 'string' && /^https?:\/\//i.test(next)) {
            a.href = next;
            if (o.targetBlank !== false) {
              a.target = '_blank';
              a.rel = 'noopener noreferrer';
            }
          }
        } catch {}
      }
    };
    _refreshHandlers.add(sync);
    sync();
    return () => _refreshHandlers.delete(sync);
  }

  // 10. prismPage.fetchDoc(url, opts?)
  async function fetchDoc(url, opts) {
    const res = await fetch(String(url), Object.assign({ credentials: 'include' }, opts || {}));
    const html = await res.text();
    const doc = new DOMParser().parseFromString(html, 'text/html');
    doc.querySelectorAll('script, iframe, object, embed').forEach((n) => n.remove());
    return {
      ok: res.ok,
      status: res.status,
      url: res.url || String(url),
      html,
      doc,
      select: (sel) => doc.querySelector(sel),
      selectAll: (sel) => Array.from(doc.querySelectorAll(sel)),
      sanitizedHtml: (dirty, sOpts) => U.sanitizedHtml(dirty, Object.assign({ baseUrl: res.url || String(url) }, sOpts || {})),
    };
  }

  // 11. prismPage.toast(message, kind?)
  let _toastStack = null;
  function toast(message, kind) {
    if (!D.body) return;
    if (!_toastStack || !_toastStack.host.isConnected) {
      const { host, root } = createClosedGlassHost('div', 'block');
      const stack = D.createElement('div');
      stack.className = 'pui-toast-stack';
      root.appendChild(stack);
      D.body.appendChild(host);
      _toastStack = { host, stack };
    }
    const item = D.createElement('div');
    const k = kind === 'ok' || kind === 'success' || kind === 'warn' || kind === 'warning' || kind === 'err' || kind === 'error' ? kind : '';
    item.className = 'pui-toast' + (k ? ' is-' + k : '');
    item.textContent = String(message ?? '');
    _toastStack.stack.appendChild(item);
    setTimeout(() => { item.remove(); }, 2800);
  }

  // 12. prismPage.storage (namespaced per identity + plugin + origin)
  // Backed by native storage, never by the site's localStorage (which the site can read and
  // which would leave a persistent marker). Reads stay synchronous: a snapshot is embedded in
  // this isolated world at injection and refreshed once from native; writes go through the bridge.
  const _psOrigin = String(location.origin || 'null');
  const _psSend = env && typeof env.storageSend === 'function' ? env.storageSend : null;
  const _psSnap = (env && env.storageSnapshot && typeof env.storageSnapshot === 'object') ? env.storageSnapshot : {};
  const _psCache = new Map(Object.entries(_psSnap[_psOrigin] || {}).filter(([, v]) => typeof v === 'string'));
  const _psEarlyWrites = new Map();
  let _psLoaded = false;
  const _psPost = (op, key, value) => {
    if (!_psSend) return;
    try { Promise.resolve(_psSend({ op, key, value })).catch(() => {}); } catch {}
  };
  const _psWrite = (key, json) => {
    const k = String(key);
    if (json === undefined) _psCache.delete(k); else _psCache.set(k, json);
    if (!_psLoaded) _psEarlyWrites.set(k, json);
    _psPost(json === undefined ? 'remove' : 'set', k, json);
  };
  // One-time migration of the legacy localStorage keys, which are then deleted from the site.
  try {
    const legacyPrefix = '__prism_ps_' + pluginId + ':';
    const legacy = [];
    for (let i = 0; i < localStorage.length; i++) {
      const k = localStorage.key(i);
      if (k && k.startsWith(legacyPrefix)) legacy.push(k);
    }
    for (const k of legacy) {
      const raw = localStorage.getItem(k);
      const short = k.slice(legacyPrefix.length);
      if (raw !== null && !_psCache.has(short)) _psWrite(short, raw);
      localStorage.removeItem(k);
    }
  } catch {}
  const _psReady = !_psSend ? Promise.resolve() : Promise.resolve(_psSend({ op: 'load' })).then((res) => {
    if (res && res.ok && res.data && typeof res.data === 'object') {
      _psCache.clear();
      for (const [k, v] of Object.entries(res.data)) if (typeof v === 'string') _psCache.set(k, v);
    }
  }).catch(() => {}).then(() => {
    _psLoaded = true;
    for (const [k, v] of _psEarlyWrites) {
      if (v === undefined) _psCache.delete(k); else _psCache.set(k, v);
    }
    _psEarlyWrites.clear();
  });
  const storageApi = Object.freeze({
    get(key, fallback) {
      const raw = _psCache.get(String(key));
      if (raw === undefined) return fallback;
      try { return JSON.parse(raw); } catch { return fallback; }
    },
    set(key, val) {
      let json;
      try { json = val === undefined ? undefined : JSON.stringify(val); } catch { return; }
      _psWrite(key, json);
    },
    remove(key) {
      _psWrite(key, undefined);
    },
    keys() {
      return Array.from(_psCache.keys());
    },
    /** Resolves once the latest values from native storage are in (writes from other tabs). */
    ready: _psReady,
  });

  // 13. prismPage.execInMain(fn, ...args)
  async function execInMain(fn, ...args) {
    if (!F(fn)) throw new Error('prismPage.execInMain requires a function');
    if (!execInMainRaw) throw new Error('prismPage.execInMain is unavailable in this world');
    const fnSrc = Function.prototype.toString.call(fn);
    const argsJson = JSON.stringify(args);
    return await execInMainRaw(fnSrc, argsJson);
  }

  function onDomChange(cb) {
    if (!F(cb)) return () => {};
    ensureObserver();
    _domChangeCallbacks.add(cb);
    return () => _domChangeCallbacks.delete(cb);
  }

  return Object.freeze({
    inline,
    slot,
    float: floatWidget,
    modal: Object.freeze(modalApi),
    lightbox: Object.freeze(lightboxApi),
    layoutRules,
    filterItems,
    infiniteScroll,
    rewriteLinks,
    fetchDoc,
    toast,
    storage: storageApi,
    execInMain,
    onDomChange,
    refresh: runAllRefresh,
  });
})
"""#

    static func contentScriptWorld(for pluginId: String) -> WKContentWorld {
        .world(name: "prism-cs-\(pluginId)")
    }

    static func buildContentScriptEnvelope(
        pluginId: String,
        scriptId: String,
        world: String,
        code: String,
        configJson: String,
        hasPrismPage: Bool,
        storageSnapshotJson: String = "{}"
    ) -> String {
        let pidJson = jsonLiteral(pluginId)
        let sidJson = jsonLiteral(scriptId)
        let safeCfg = configJson.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)

        let bridgeBlock: String
        let isolatedExtras: String
        if world == "isolated" {
            let cssJson = jsonLiteral(liquidGlassCss)
            bridgeBlock = """
            const __listeners = new Map();
            window.__prismCsDispatch = window.__prismCsDispatch || {};
            window.__prismCsDispatch[\(pidJson)] = (msg) => {
              if (!msg || !msg.requestId) return;
              const key = String(msg.pluginId || '') + '::' + String(msg.channel || '');
              const set = __listeners.get(key);
              if (!set || set.size === 0) {
                window.webkit?.messageHandlers?.prismPluginPageBridge?.postMessage({ __reply: true, requestId: msg.requestId, ok: true, data: null });
                return;
              }
              let firstPromise = null;
              for (const fn of set) {
                try {
                  const r = fn(msg.payload);
                  if (firstPromise === null) firstPromise = Promise.resolve(r);
                } catch (err) {
                  if (firstPromise === null) firstPromise = Promise.reject(err);
                }
              }
              Promise.resolve(firstPromise).then(
                (data) => window.webkit?.messageHandlers?.prismPluginPageBridge?.postMessage({ __reply: true, requestId: msg.requestId, ok: true, data }),
                (err) => window.webkit?.messageHandlers?.prismPluginPageBridge?.postMessage({ __reply: true, requestId: msg.requestId, ok: false, error: err && err.message ? err.message : String(err) })
              );
            };
            const prismBridge = Object.freeze({
              emit: (targetPluginId, channel, payload) => {
                const h = window.webkit?.messageHandlers?.prismPluginPageBridge;
                if (!h) return Promise.resolve({ ok: false, offline: true });
                return h.postMessage({ pluginId: String(targetPluginId || \(pidJson)), channel: String(channel || ''), payload });
              },
              on: (targetPluginId, channel, handler) => {
                if (typeof handler !== 'function') return () => {};
                const key = String(targetPluginId || \(pidJson)) + '::' + String(channel || '');
                let set = __listeners.get(key);
                if (!set) { set = new Set(); __listeners.set(key, set); }
                set.add(handler);
                return () => { set.delete(handler); };
              },
              getConfig: () => Promise.resolve(__config)
            });
            """
            isolatedExtras = """
            const __execInMainRaw = async (fnSrc, argsJson) => {
              const h = window.webkit?.messageHandlers?.prismPluginPageBridge;
              if (!h) throw new Error('execInMain bridge unavailable');
              const res = await h.postMessage({ __execInMain: true, fnSrc, argsJson });
              if (res && res.ok) return res.data;
              throw new Error((res && res.error) || 'execInMain failed');
            };
            const prismUI = (\(prismUiFactoryScript))({});
            const __storageSend = async (msg) => {
              const h = window.webkit?.messageHandlers?.prismPluginPageBridge;
              if (!h) return { ok: false };
              return await h.postMessage(Object.assign({ __storage: true }, msg));
            };
            const __storageSnapshot = \(storageSnapshotJson);
            const prismPage = \(hasPrismPage ? "(\(prismPageFactoryScript))({ prismUI, prismBridge, pluginId: \(pidJson), scriptId: \(sidJson), execInMainRaw: __execInMainRaw, liquidGlassCss: \(cssJson), storageSend: __storageSend, storageSnapshot: __storageSnapshot })" : "undefined");
            """
        } else {
            // Main (.page) world: zero window.* writes or webkit.messageHandlers exposure
            bridgeBlock = """
            const prismBridge = Object.freeze({
              emit: () => Promise.resolve({ ok: false, offline: true }),
              on: () => () => {},
              getConfig: () => Promise.resolve(__config)
            });
            """
            isolatedExtras = "const prismUI = undefined; const prismPage = undefined;"
        }

        return """
        (function(__buildEnv) {
          'use strict';
          const prismEnv = __buildEnv();
          const { prismUI, prismPage, prismBridge, config } = prismEnv;
          try {
        \(code)
          } catch (err) {
            console.error('[Prism Plugin ContentScript Error]', \(pidJson), \(sidJson), err);
          }
        })((function() {
          'use strict';
          const __config = Object.freeze(\(safeCfg));
          \(bridgeBlock)
          \(isolatedExtras)
          return Object.freeze({ prismUI, prismPage, prismBridge, config: __config });
        }));
        //# sourceURL=prism-cs://\(pluginId)/\(scriptId).js
        """
    }

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }
}
