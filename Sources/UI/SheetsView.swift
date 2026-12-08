import LocalAuthentication
import SwiftUI
import WebKit

struct MenuSheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager
    @ObservedObject var handoffService: HandoffService
    @ObservedObject private var updateChecker = AppUpdateChecker.shared
    let onOpenSubSheet: (BrowserRootView.ActiveSheet) -> Void
    var onSendPhotoToDesktop: (() -> Void)? = nil
    @State private var showClearCacheConfirm = false
    @Environment(\.dismiss) private var dismiss

    private var appVersionLabel: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.2"
    }

    var body: some View {
        NavigationStack {
            List {
                if updateChecker.hasUpdate, let latest = updateChecker.latestVersion {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.down.app.fill")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.t("发现新版本 Prism v\(latest)", "Prism v\(latest) Available"))
                                        .font(.subheadline.weight(.semibold))
                                    if let notes = updateChecker.releaseNotes, !notes.isEmpty {
                                        Text(notes)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            HStack(spacing: 10) {
                                if let dlUrl = updateChecker.downloadURL {
                                    Button {
                                        tabManager.createTab(url: dlUrl, activate: true)
                                        dismiss()
                                    } label: {
                                        Label(L10n.t("下载新版 IPA", "Download IPA"), systemImage: "arrow.down.circle.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                Button {
                                    UIPasteboard.general.string = AppUpdateChecker.repoURLString
                                    tabManager.syncClipboardChangeCount()
                                    tabManager.showToast(L10n.t("已复制自签源地址", "Repo URL copied"))
                                } label: {
                                    Label(L10n.t("复制自签源", "Copy Repo"), systemImage: "doc.on.doc")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section {
                    let isNewTab = tabManager.activeTab?.isNewTab ?? true
                    let activeURL = tabManager.activeTab.flatMap { URL(string: $0.urlString) }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                        QuickMenuTile(
                            title: L10n.t("新标签", "New Tab"),
                            icon: "plus.square",
                            color: .blue
                        ) {
                            tabManager.createTab(url: nil, activate: true)
                            dismiss()
                        }
                        QuickMenuTile(
                            title: L10n.t("无痕标签", "Private"),
                            icon: "eye.slash.fill",
                            color: .purple
                        ) {
                            tabManager.createTab(url: nil, isPrivate: true, activate: true)
                            dismiss()
                        }
                        QuickMenuTile(
                            title: tabManager.isCurrentBookmarked() ? L10n.t("已收藏", "Saved") : L10n.t("收藏", "Bookmark"),
                            icon: tabManager.isCurrentBookmarked() ? "star.fill" : "star",
                            color: .orange
                        ) {
                            tabManager.toggleBookmarkCurrentPage()
                            dismiss()
                        }
                        QuickMenuTile(
                            title: (tabManager.activeTab?.isTranslated == true) ? L10n.t("原文", "Original") : L10n.t("翻译", "Translate"),
                            icon: "character.book.closed",
                            color: .indigo
                        ) {
                            tabManager.togglePageTranslation()
                            dismiss()
                        }
                        QuickMenuTile(
                            title: tabManager.desktopMode ? L10n.t("移动版", "Mobile") : L10n.t("桌面版", "Desktop"),
                            icon: "desktopcomputer",
                            color: .teal
                        ) {
                            tabManager.toggleDesktopUserAgent()
                            dismiss()
                        }
                        QuickMenuTile(
                            title: L10n.t("页内查找", "Find"),
                            icon: "magnifyingglass",
                            color: .mint
                        ) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                tabManager.findInActivePage("")
                            }
                        }
                        .disabled(isNewTab)
                        .opacity(isNewTab ? 0.42 : 1)
                        QuickMenuTile(
                            title: L10n.t("分享", "Share"),
                            icon: "square.and.arrow.up",
                            color: .cyan
                        ) {
                            guard let shareUrl = activeURL else { return }
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                BrowserRootView.presentSystemShareSheet(items: [shareUrl])
                            }
                        }
                        .disabled(isNewTab || activeURL == nil)
                        .opacity((isNewTab || activeURL == nil) ? 0.42 : 1)
                        QuickMenuTile(
                            title: L10n.t("清缓存", "Clear Data"),
                            icon: "eraser",
                            color: .pink
                        ) {
                            showClearCacheConfirm = true
                        }
                    }
                    .padding(.vertical, 4)
                }

                if tabManager.isEffectiveAppDark && tabManager.webDarkModeFollowTheme,
                   let host = tabManager.activeTabHTTPHost {
                    Section {
                        Button {
                            tabManager.toggleWebDarkWhitelistForActiveTab()
                            dismiss()
                        } label: {
                            HStack {
                                Label(
                                    tabManager.isActiveTabWebDarkWhitelisted
                                        ? L10n.t("🌙 恢复此网站网页深色", "🌙 Enable Web Dark Mode")
                                        : L10n.t("🌙 在此网站关闭网页深色", "🌙 Disable Web Dark Mode"),
                                    systemImage: tabManager.isActiveTabWebDarkWhitelisted ? "moon.fill" : "moon.zzz"
                                )
                                Spacer()
                                Text(host)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if let tab = tabManager.activeTab, tab.hasVideo && !tab.isNewTab {
                    Section(L10n.t("视频控制", "Video Controls")) {
                        Button {
                            tab.webView?.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('pip');", completionHandler: nil)
                            dismiss()
                        } label: {
                            Label(L10n.t("开启 / 退出画中画", "Toggle Picture-in-Picture"), systemImage: "pip.enter")
                        }

                        Picker(selection: Binding(
                            get: { tab.playbackRate },
                            set: { rate in
                                tab.playbackRate = rate
                                tab.webView?.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('rate', \(rate));", completionHandler: nil)
                            }
                        )) {
                            ForEach([1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { rate in
                                Text("\(String(format: "%.2gx", rate))").tag(rate)
                            }
                        } label: {
                            Label(L10n.t("播放倍速", "Playback Speed"), systemImage: "gauge.with.dots.needle.67percent")
                        }
                    }
                }

                if syncEngine.loggedIn {
                    Section(L10n.t("跨端接力", "Cross-Device Handoff")) {
                        if let tab = tabManager.activeTab, !tab.isNewTab {
                            Button {
                                Task {
                                    let ok = await handoffService.push(
                                        kind: tab.hasVideo ? "video" : "tab",
                                        title: tab.title,
                                        url: tab.urlString,
                                        videoSeconds: tab.hasVideo ? tab.videoSeconds : nil,
                                        syncEngine: syncEngine
                                    )
                                    tabManager.showToast(ok ? L10n.t("已推送到 Windows 桌面端", "Sent to Windows desktop") : L10n.t("发送失败", "Failed"))
                                }
                                dismiss()
                            } label: {
                                Label(L10n.t("发送当前页至 Windows 桌面端", "Send Tab to Windows Desktop"), systemImage: "laptopcomputer.and.arrow.down")
                            }
                        }

                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                                onSendPhotoToDesktop?()
                            }
                        } label: {
                            Label(L10n.t("🖼 发送相册图片至电脑", "🖼 Send Photo to Desktop"), systemImage: "photo.on.rectangle.angled")
                        }

                        Button {
                            dismiss()
                            tabManager.pushSmartClipboardToDesktop()
                        } label: {
                            Label(L10n.t("📋 发送剪贴板至电脑", "📋 Send Clipboard to Desktop"), systemImage: "doc.on.clipboard")
                        }
                    }
                }

                Section(L10n.t("核心工具", "Tools")) {
                    Button {
                        onOpenSubSheet(.bookmarksHistory)
                    } label: {
                        Label(
                            L10n.t("书签与历史记录 (\(syncEngine.bookmarks.count)/\(syncEngine.history.count))", "Bookmarks & History (\(syncEngine.bookmarks.count)/\(syncEngine.history.count))"),
                            systemImage: "books.vertical"
                        )
                    }

                    Button {
                        onOpenSubSheet(.userscripts)
                    } label: {
                        Label(
                            L10n.t("Prism 插件中心 (\(syncEngine.sidebarPlugins.count + syncEngine.userscripts.count))", "Prism Plugins (\(syncEngine.sidebarPlugins.count + syncEngine.userscripts.count))"),
                            systemImage: "puzzlepiece.extension"
                        )
                    }

                    Button {
                        onOpenSubSheet(.account)
                    } label: {
                        Label(
                            syncEngine.loggedIn
                                ? "Prism Account (\(syncEngine.email))"
                                : L10n.t("登录 Prism Account 云同步", "Sign in to Prism Account"),
                            systemImage: "person.crop.circle.badge.checkmark"
                        )
                    }

                    Button {
                        onOpenSubSheet(.profiles)
                    } label: {
                        let activeProf = tabManager.activeProfile
                        HStack {
                            Label(L10n.t("隔离身份与网络代理", "Profiles & Network Proxy"), systemImage: "person.2.badge.key")
                            Spacer()
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(activeProf.swiftColor)
                                    .frame(width: 8, height: 8)
                                Text(activeProf.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Button {
                        onOpenSubSheet(.vault)
                    } label: {
                        Label(L10n.t("面容 ID 密码管家 (\(syncEngine.passwords.count))", "Password Vault (\(syncEngine.passwords.count))"), systemImage: "key.viewfinder")
                    }

                    Button {
                        onOpenSubSheet(.sniffer)
                    } label: {
                        Label(
                            L10n.t("媒体嗅探器 (\(tabManager.activeTab?.sniffedMedia.count ?? 0))", "Media Sniffer (\(tabManager.activeTab?.sniffedMedia.count ?? 0))"),
                            systemImage: "film.stack"
                        )
                    }

                    Button {
                        onOpenSubSheet(.reader)
                    } label: {
                        Label(L10n.t("沉浸式阅读模式", "Reader Mode"), systemImage: "doc.plaintext")
                    }
                    .disabled(tabManager.activeTab?.isNewTab != false)

                    Button {
                        onOpenSubSheet(.downloads)
                    } label: {
                        Label(
                            L10n.t("下载管理 (\(tabManager.downloads.count))", "Downloads (\(tabManager.downloads.count))"),
                            systemImage: "arrow.down.circle"
                        )
                    }

                    Button {
                        onOpenSubSheet(.devtools)
                    } label: {
                        Label(L10n.t("移动端 DevTools 调试器", "Mobile DevTools"), systemImage: "wrench.and.screwdriver")
                    }

                    Button {
                        guard let tab = tabManager.activeTab, !tab.isNewTab, let webView = tab.webView else { return }
                        let pageTitle = tab.title
                        dismiss()
                        tabManager.showToast(L10n.t("正在生成网页 PDF...", "Generating PDF..."))
                        Task {
                            do {
                                let pdfURL = try await PageExportService.exportPDF(from: webView, title: pageTitle)
                                await MainActor.run {
                                    BrowserRootView.presentSystemShareSheet(items: [pdfURL])
                                }
                            } catch {
                                await MainActor.run {
                                    tabManager.showToast(L10n.t("导出 PDF 失败：\(error.localizedDescription)", "PDF export failed"))
                                }
                            }
                        }
                    } label: {
                        Label(L10n.t("导出网页为 PDF", "Export Page as PDF"), systemImage: "doc.richtext")
                    }
                    .disabled(tabManager.activeTab?.isNewTab != false)

                    Button {
                        guard let tab = tabManager.activeTab, !tab.isNewTab, let webView = tab.webView else { return }
                        dismiss()
                        tabManager.showToast(L10n.t("正在拼接整页长截图...", "Capturing full-page screenshot..."))
                        Task {
                            if let image = await PageExportService.captureFullPageScreenshot(from: webView) {
                                await MainActor.run {
                                    BrowserRootView.saveImageToPhotosOrShare(image) {
                                        tabManager.showToast(L10n.t("整页长截图已保存到相册", "Full-page screenshot saved to Photos"))
                                    }
                                }
                            } else {
                                await MainActor.run {
                                    tabManager.showToast(L10n.t("长截图生成失败，请重试", "Screenshot failed"))
                                }
                            }
                        }
                    } label: {
                        Label(L10n.t("整页长截图（保存相册）", "Full-Page Screenshot"), systemImage: "camera.viewfinder")
                    }
                    .disabled(tabManager.activeTab?.isNewTab != false)
                }

                Section(L10n.t("防护与偏好", "Protection & Preferences")) {
                    if let tab = tabManager.activeTab, !tab.isNewTab {
                        HStack {
                            Label(L10n.t("本页已拦截强跳与追踪", "Blocked on Current Page"), systemImage: "checkmark.shield")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(L10n.t("\(tab.blockedCount) 次", "\(tab.blockedCount)"))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(tab.blockedCount > 0 ? .green : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    (tab.blockedCount > 0 ? Color.green.opacity(0.14) : Color(.tertiarySystemFill)),
                                    in: Capsule()
                                )
                        }
                    }
                    Toggle(L10n.t("屏蔽追踪与广告", "Ad & Tracker Blocker"), isOn: $tabManager.adblockEnabled)
                    Toggle(L10n.t("拦截强跳 App Store / 外部App", "Block Rogue App Jumps"), isOn: $tabManager.blockRogueAppJumps)
                    if tabManager.blockRogueAppJumps, let host = tabManager.activeTabHTTPHost {
                        Toggle(isOn: Binding(
                            get: { tabManager.isActiveTabAppJumpWhitelisted },
                            set: { _ in tabManager.toggleAppJumpWhitelistForActiveTab() }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.t("在此网站允许打开外部 App", "Allow External Apps on This Site"))
                                Text(host)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    if !tabManager.appJumpWhitelistHosts.isEmpty {
                        Button(role: .destructive) {
                            tabManager.clearAppJumpWhitelist()
                        } label: {
                            Label(
                                L10n.t(
                                    "清空外部 App 豁免域名 (\(tabManager.appJumpWhitelistHosts.count))",
                                    "Clear External App Exceptions (\(tabManager.appJumpWhitelistHosts.count))"
                                ),
                                systemImage: "hand.raised.slash"
                            )
                        }
                    }
                    Toggle(L10n.t("英文网页自动翻译", "Auto-Translate English Pages"), isOn: $tabManager.autoTranslateEnglish)
                    Picker(L10n.t("翻译目标语言", "Translation Target"), selection: $tabManager.translationTargetLang) {
                        ForEach(TranslatorService.targetLanguages) { opt in
                            Text(L10n.t(opt.labelZh, opt.labelEn)).tag(opt.code)
                        }
                    }
                    Toggle(L10n.t("自动去除链接追踪参数", "Strip Link Tracking Parameters"), isOn: $tabManager.stripTrackingParams)
                    Toggle(L10n.t("地址栏回车直达首位命中站点", "Enter Opens Top Hit in Address Bar"), isOn: $tabManager.omniboxEnterTopHitEnabled)
                    Toggle(L10n.t("深色模式下自动将网页变暗", "Auto-Darken Webpages in Dark Mode"), isOn: $tabManager.webDarkModeFollowTheme)
                    if !tabManager.webDarkModeWhitelistHosts.isEmpty {
                        Button(role: .destructive) {
                            tabManager.clearWebDarkWhitelist()
                        } label: {
                            Label(
                                L10n.t(
                                    "清空网页深色豁免域名 (\(tabManager.webDarkModeWhitelistHosts.count))",
                                    "Clear Web Dark Exceptions (\(tabManager.webDarkModeWhitelistHosts.count))"
                                ),
                                systemImage: "moon.circle"
                            )
                        }
                    }
                    Picker(L10n.t("搜索引擎", "Search Engine"), selection: $tabManager.searchEngine) {
                        ForEach(SearchEngineOption.allCases, id: \.self) { eng in
                            Text(eng.title).tag(eng)
                        }
                    }
                    .onChange(of: tabManager.searchEngine) { _, val in
                        UserDefaults.standard.set(val.rawValue, forKey: "prism.searchEngine")
                    }
                    Picker(L10n.t("外观主题", "Theme"), selection: $tabManager.appTheme) {
                        Text(L10n.t("跟随系统", "System")).tag(AppTheme.system)
                        Text(L10n.t("浅色", "Light")).tag(AppTheme.light)
                        Text(L10n.t("深色", "Dark")).tag(AppTheme.dark)
                    }
                    .onChange(of: tabManager.appTheme) { _, val in
                        UserDefaults.standard.set(val.rawValue, forKey: "prism.theme")
                    }
                    Picker(L10n.t("界面语言", "Interface Language"), selection: $tabManager.appLanguage) {
                        Text(L10n.t("跟随系统", "System")).tag(AppLanguageSetting.system)
                        Text("简体中文").tag(AppLanguageSetting.zhCN)
                        Text("English").tag(AppLanguageSetting.en)
                    }
                    if syncEngine.loggedIn {
                        Picker(L10n.t("自动云同步频率", "Auto Cloud Sync"), selection: Binding(
                            get: { syncEngine.autoSyncIntervalMinutes },
                            set: { syncEngine.updateAutoSyncInterval($0) }
                        )) {
                            Text(L10n.t("仅手动", "Manual")).tag(0)
                            Text(L10n.t("每 1 分钟", "Every 1 min")).tag(1)
                            Text(L10n.t("每 5 分钟", "Every 5 min")).tag(5)
                            Text(L10n.t("每 15 分钟", "Every 15 min")).tag(15)
                            Text(L10n.t("每 30 分钟", "Every 30 min")).tag(30)
                        }
                    }

                    Button {
                        Task {
                            await updateChecker.checkForUpdates(manual: true)
                            if let err = updateChecker.lastCheckError {
                                tabManager.showToast(L10n.t("检查更新失败：\(err)", "Update check failed: \(err)"))
                            } else if updateChecker.hasUpdate, let v = updateChecker.latestVersion {
                                tabManager.showToast(L10n.t("发现新版本 Prism v\(v)", "Prism v\(v) available"))
                            } else {
                                tabManager.showToast(L10n.t("已是最新版本 (v\(appVersionLabel))", "Up to date (v\(appVersionLabel))"))
                            }
                        }
                    } label: {
                        HStack {
                            Label(L10n.t("检查版本更新", "Check for Updates"), systemImage: "arrow.triangle.2.circlepath.circle")
                            Spacer()
                            if updateChecker.isChecking {
                                ProgressView().controlSize(.small)
                            } else if updateChecker.hasUpdate, let v = updateChecker.latestVersion {
                                Text("v\(v)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.red, in: Capsule())
                            } else {
                                Text("v\(appVersionLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(updateChecker.isChecking)
                }
            }
            .navigationTitle("Prism v\(appVersionLabel)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
            .alert(L10n.t("清除当前身份浏览数据？", "Clear Active Profile Data?"), isPresented: $showClearCacheConfirm) {
                Button(L10n.t("取消", "Cancel"), role: .cancel) {}
                Button(L10n.t("清除", "Clear"), role: .destructive) {
                    let prof = tabManager.activeProfile
                    Task {
                        await tabManager.clearWebsiteData(for: prof)
                    }
                    dismiss()
                }
            } message: {
                Text(L10n.t(
                    "将清空当前身份（\(tabManager.activeProfile.name)）的 Cookie、缓存与本地存储。",
                    "Clears cookies, cache, and local storage for \"\(tabManager.activeProfile.name)\"."
                ))
            }
        }
    }
}

private struct QuickMenuTile: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 44, height: 44)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(MenuTilePressStyle())
    }
}

private struct MenuTilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

// MARK: - Account Sheet

struct AccountSheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @State private var isRegister = false
    @State private var isResetMode = false
    @State private var email = ""
    @State private var password = ""
    @State private var otpCode = ""
    @State private var recoveryKeyInput = ""
    @State private var generatedRecoveryKey: String?
    @State private var codeCountdown = 0
    @State private var customMinutes = "10"
    @State private var busy = false
    @State private var statusMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if syncEngine.loggedIn {
                    Section(L10n.t("已连接账户", "Connected Account")) {
                        LabeledContent(L10n.t("邮箱", "Email"), value: syncEngine.email)
                        LabeledContent(L10n.t("自动同步状态", "Status"), value: syncEngine.autoSyncIntervalMinutes > 0 ? L10n.t("自动开启", "Auto On") : L10n.t("仅手动", "Manual"))
                        if let ts = syncEngine.lastSyncedAt {
                            LabeledContent(L10n.t("上次同步", "Last Sync"), value: Date(timeIntervalSince1970: ts / 1000).formatted(date: .omitted, time: .shortened))
                        }
                    }

                    Section(L10n.t("自动同步频率", "Sync Interval")) {
                        Picker(L10n.t("频率", "Frequency"), selection: Binding(
                            get: { [1, 5, 15, 30, 60, 0].contains(syncEngine.autoSyncIntervalMinutes) ? syncEngine.autoSyncIntervalMinutes : -1 },
                            set: { newVal in
                                if newVal >= 0 {
                                    syncEngine.updateAutoSyncInterval(newVal)
                                } else {
                                    let val = Int(customMinutes) ?? 10
                                    syncEngine.updateAutoSyncInterval(min(720, max(2, val)))
                                }
                            }
                        )) {
                            Text(L10n.t("每 1 分钟", "Every 1 min")).tag(1)
                            Text(L10n.t("每 5 分钟 (默认)", "Every 5 min")).tag(5)
                            Text(L10n.t("每 15 分钟", "Every 15 min")).tag(15)
                            Text(L10n.t("每 30 分钟", "Every 30 min")).tag(30)
                            Text(L10n.t("每 1 小时", "Every 1 hour")).tag(60)
                            Text(L10n.t("自定义...", "Custom...")).tag(-1)
                            Text(L10n.t("仅手动同步", "Manual only")).tag(0)
                        }
                        if ![1, 5, 15, 30, 60, 0].contains(syncEngine.autoSyncIntervalMinutes) {
                            HStack {
                                TextField(L10n.t("分钟 (2-720)", "Minutes"), text: $customMinutes)
                                    .keyboardType(.numberPad)
                                Button(L10n.t("应用", "Apply")) {
                                    let val = Int(customMinutes) ?? 10
                                    syncEngine.updateAutoSyncInterval(min(720, max(2, val)))
                                }
                            }
                        }
                        Button {
                            Task { await syncEngine.syncNow(forceFullPull: false) }
                        } label: {
                            HStack {
                                if syncEngine.syncing { ProgressView().padding(.trailing, 4) }
                                Text(L10n.t("立即同步云端数据", "Sync Cloud Data Now"))
                            }
                        }
                    }

                    Section {
                        Toggle(L10n.t("密码库", "Passwords"), isOn: $syncEngine.scopes.passwords)
                        Toggle(L10n.t("书签", "Bookmarks"), isOn: $syncEngine.scopes.bookmarks)
                        Toggle(L10n.t("首页快捷方式", "Home Shortcuts"), isOn: $syncEngine.scopes.home_shortcuts)
                        Toggle(L10n.t("历史记录", "History"), isOn: $syncEngine.scopes.history)
                        Toggle(L10n.t("通用设置", "General Settings"), isOn: $syncEngine.scopes.settings)
                        Toggle(L10n.t("油猴脚本", "Userscripts"), isOn: $syncEngine.scopes.userscripts)
                        Toggle(L10n.t("侧边栏插件", "Sidebar Plugins"), isOn: $syncEngine.scopes.plugins)
                    } header: {
                        Text(L10n.t("同步作用域", "Scopes"))
                    } footer: {
                        Text(L10n.t("身份配置仅保存在本机，不与桌面端同步。", "Profiles are kept locally on this device and are not synced with Desktop."))
                    }

                    Section {
                        Button(L10n.t("🗝️ 生成 / 备份 24 位恢复密钥", "🗝️ Generate 24-Char Recovery Key")) {
                            Task {
                                let (ok, res) = await syncEngine.generateRecoveryKey()
                                if ok, let key = res {
                                    generatedRecoveryKey = key
                                    UIPasteboard.general.string = key
                                    statusMessage = L10n.t("已复制 24 位恢复密钥到剪贴板，请妥善保存！", "Recovery key copied!")
                                } else {
                                    statusMessage = res
                                }
                            }
                        }
                        if let rec = generatedRecoveryKey {
                            Text(rec)
                                .font(.caption.monospaced().bold())
                                .textSelection(.enabled)
                        }
                        if let msg = statusMessage {
                            Text(msg).font(.caption).foregroundStyle(.blue)
                        }
                        Button(L10n.t("退出登录", "Sign Out"), role: .destructive) {
                            syncEngine.logout()
                        }
                    }
                } else {
                    if !isResetMode {
                        Section {
                            Picker("", selection: $isRegister) {
                                Text(L10n.t("登录", "Sign In")).tag(false)
                                Text(L10n.t("注册账号", "Create Account")).tag(true)
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                    Section {
                        TextField(L10n.t("邮箱地址", "Email"), text: $email)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if isRegister || isResetMode {
                            HStack {
                                TextField(L10n.t("6 位邮箱验证码", "6-digit code"), text: $otpCode)
                                    .keyboardType(.numberPad)
                                Button(codeCountdown > 0 ? "\(codeCountdown)s" : L10n.t("发送验证码", "Send Code")) {
                                    Task {
                                        let (ok, err) = isResetMode
                                            ? await syncEngine.sendResetCode(email: email)
                                            : await syncEngine.sendVerificationCode(email: email)
                                        statusMessage = ok ? L10n.t("验证码已发送至邮箱", "Code sent") : err
                                        if ok { startCountdown() }
                                    }
                                }
                                .disabled(codeCountdown > 0 || email.isEmpty)
                            }
                        }
                        SecureField(
                            isResetMode ? L10n.t("设置新主密码", "New Master Password") : L10n.t("主密码 (零知识端到端密钥)", "Master Password"),
                            text: $password
                        )
                        if isResetMode {
                            TextField(L10n.t("24 位恢复密钥（选填）", "24-char recovery key (optional)"), text: $recoveryKeyInput)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                        }
                    } footer: {
                        Text(
                            isResetMode
                                ? L10n.t("未填恢复密钥将重置云端旧密文；若填写可无损迁移云端数据。", "Leave recovery key blank to reset cloud vault; provide key for lossless migration.")
                                : L10n.t("PBKDF2 600,000 次 + HKDF + AES-256-GCM 本地加密，与桌面端密钥完全互通。", "PBKDF2 600k + HKDF + AES-256-GCM zero-knowledge sync compatible with Windows.")
                        )
                    }
                    if let msg = syncEngine.lastError ?? statusMessage {
                        Text(msg).font(.caption).foregroundStyle(.red)
                    }
                    Button {
                        Task {
                            busy = true
                            let ok: Bool
                            if isResetMode {
                                ok = await syncEngine.resetPassword(email: email, code: otpCode, newPassword: password, recoveryKey: recoveryKeyInput)
                            } else if isRegister {
                                ok = await syncEngine.register(email: email, password: password, code: otpCode)
                            } else {
                                ok = await syncEngine.login(email: email, password: password)
                            }
                            busy = false
                            if ok { dismiss() }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView() }
                            Text(
                                isResetMode
                                    ? L10n.t("验证并重置主密码", "Verify & Reset Password")
                                    : (isRegister ? L10n.t("创建零知识账户", "Create Account") : L10n.t("登录并解锁同步", "Sign In & Sync"))
                            )
                            .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(busy || email.isEmpty || password.count < 6)

                    if !isRegister {
                        Button(isResetMode ? L10n.t("返回登录", "Back to Sign In") : L10n.t("忘记主密码？", "Forgot master password?")) {
                            isResetMode.toggle()
                            statusMessage = nil
                        }
                        .font(.caption)
                    }
                }
            }
            .navigationTitle("Prism Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func startCountdown() {
        codeCountdown = 60
        Task {
            while codeCountdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                codeCountdown -= 1
            }
        }
    }
}

// MARK: - Profiles & Proxy Sheet

private enum ProfileEditorSheetTarget: Identifiable {
    case create
    case edit(BrowserProfile)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let p): return p.id
        }
    }
}

struct ProfilesSheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager
    @State private var editorTarget: ProfileEditorSheetTarget?
    @State private var pendingDeleteProfile: BrowserProfile?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(syncEngine.profiles) { prof in
                        profileRow(prof)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    tabManager.createTab(url: nil, profileId: prof.id, activate: true)
                                    dismiss()
                                } label: {
                                    Label(L10n.t("新标签页", "New Tab"), systemImage: "plus.square")
                                }
                                .tint(.blue)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if prof.id != "default" {
                                    Button(role: .destructive) {
                                        pendingDeleteProfile = prof
                                    } label: {
                                        Label(L10n.t("删除", "Delete"), systemImage: "trash")
                                    }
                                }
                                Button {
                                    editorTarget = .edit(prof)
                                } label: {
                                    Label(L10n.t("编辑", "Edit"), systemImage: "slider.horizontal.3")
                                }
                                .tint(.indigo)
                            }
                            .contextMenu {
                                Button {
                                    tabManager.switchProfileForActiveTab(prof.id)
                                    dismiss()
                                } label: {
                                    Label(L10n.t("当前标签切换至此身份", "Switch Active Tab to Profile"), systemImage: "arrow.left.arrow.right")
                                }
                                Button {
                                    tabManager.createTab(url: nil, profileId: prof.id, activate: true)
                                    dismiss()
                                } label: {
                                    Label(L10n.t("用此身份新建标签页", "New Tab with Profile"), systemImage: "plus.square")
                                }
                                Button {
                                    editorTarget = .edit(prof)
                                } label: {
                                    Label(L10n.t("编辑时区 / 语言 / 代理", "Edit Timezone / Language / Proxy"), systemImage: "slider.horizontal.3")
                                }
                                Button(role: .destructive) {
                                    Task {
                                        await tabManager.clearWebsiteData(for: prof)
                                    }
                                } label: {
                                    Label(L10n.t("清除 Cookie 与缓存", "Clear Cookies & Cache"), systemImage: "eraser")
                                }
                                if prof.id != "default" {
                                    Button(role: .destructive) {
                                        pendingDeleteProfile = prof
                                    } label: {
                                        Label(L10n.t("删除身份", "Delete Profile"), systemImage: "trash")
                                    }
                                }
                            }
                    }
                } header: {
                    Text(L10n.t("共 \(syncEngine.profiles.count) 个隔离身份", "\(syncEngine.profiles.count) Isolated Profiles"))
                } footer: {
                    Text(L10n.t(
                        "点击身份可立即切换当前标签页；点击右侧按钮或左滑可配置该身份的代理、时区、网页语言与指纹伪装。",
                        "Tap a profile to switch the active tab, or tap the edit icon to configure proxy, timezone, language, and fingerprint spoofing."
                    ))
                }
            }
            .navigationTitle(L10n.t("隔离身份 (Profile)", "Isolated Profiles"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.t("新建", "New")) {
                        editorTarget = .create
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
            .sheet(item: $editorTarget) { target in
                switch target {
                case .create:
                    ProfileEditorView(syncEngine: syncEngine, tabManager: tabManager, existingProfile: nil)
                case .edit(let prof):
                    ProfileEditorView(syncEngine: syncEngine, tabManager: tabManager, existingProfile: prof)
                }
            }
            .alert(
                L10n.t("删除隔离身份？", "Delete Profile?"),
                isPresented: Binding(
                    get: { pendingDeleteProfile != nil },
                    set: { if !$0 { pendingDeleteProfile = nil } }
                )
            ) {
                Button(L10n.t("取消", "Cancel"), role: .cancel) {
                    pendingDeleteProfile = nil
                }
                Button(L10n.t("删除", "Delete"), role: .destructive) {
                    if let prof = pendingDeleteProfile, prof.id != "default" {
                        syncEngine.deleteProfile(id: prof.id)
                        Task {
                            await ProfileDataStoreRegistry.shared.removeDataStore(for: prof.id)
                        }
                        tabManager.showToast(L10n.t("已删除身份 \"\(prof.name)\"", "Deleted profile \"\(prof.name)\""))
                    }
                    pendingDeleteProfile = nil
                }
            } message: {
                Text(L10n.t(
                    "将删除 \"\(pendingDeleteProfile?.name ?? "")\"，其标签页会自动切回默认身份。",
                    "Deletes \"\(pendingDeleteProfile?.name ?? "")\" and switches its tabs back to Default."
                ))
            }
        }
    }

    @ViewBuilder
    private func profileRow(_ prof: BrowserProfile) -> some View {
        let isActive = prof.id == tabManager.activeProfile.id
        let spoofingOn = ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: prof)
        let effTz = ProfileDataStoreRegistry.shared.effectiveTimezone(for: prof)
        let effLang = ProfileDataStoreRegistry.shared.effectiveLanguage(for: prof)

        HStack(spacing: 12) {
            Button {
                tabManager.switchProfileForActiveTab(prof.id)
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(prof.swiftColor)
                        .frame(width: 14, height: 14)
                        .overlay(
                            Circle()
                                .stroke(Color.primary.opacity(isActive ? 0.45 : 0.12), lineWidth: isActive ? 2 : 1)
                                .padding(-2)
                        )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(prof.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isActive {
                                Text(L10n.t("当前", "Active"))
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.blue)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.blue.opacity(0.12), in: Capsule())
                            }
                        }

                        HStack(spacing: 6) {
                            profileBadge(
                                text: proxyBadgeText(prof),
                                tint: prof.proxyMode == .custom ? .cyan : .secondary
                            )
                            if spoofingOn {
                                let hasManualTz = !(prof.fingerprint.timezone ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                let tzBadge: String = {
                                    if let effTz {
                                        return hasManualTz ? effTz : L10n.t("自动: \(effTz)", "Auto: \(effTz)")
                                    }
                                    return L10n.t("待对齐时区", "Auto TZ")
                                }()
                                profileBadge(
                                    text: tzBadge,
                                    tint: .indigo
                                )
                                if let effLang {
                                    profileBadge(text: effLang, tint: .purple)
                                }
                            } else {
                                profileBadge(
                                    text: L10n.t("纯净模式", "Pure"),
                                    tint: .green
                                )
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                editorTarget = .edit(prof)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color(.tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("编辑身份设置", "Edit Profile Settings"))
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func profileBadge(text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func proxyBadgeText(_ prof: BrowserProfile) -> String {
        switch prof.proxyMode ?? .system {
        case .system:
            return L10n.t("系统代理", "System Proxy")
        case .direct:
            return L10n.t("直连", "Direct")
        case .custom:
            let trimmed = prof.proxyRules.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return L10n.t("自定义代理", "Custom Proxy")
            }
            if let comps = URLComponents(string: trimmed.contains("://") ? trimmed : "http://\(trimmed)"),
               let host = comps.host, !host.isEmpty {
                if let port = comps.port {
                    return "\(host):\(port)"
                }
                return host
            }
            return trimmed
        }
    }
}

// MARK: - Password Vault Sheet

struct VaultSheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @State private var search = ""
    @State private var unlockedIds = Set<String>()
    @State private var copiedFeedbackId: String?
    @State private var showAddEntrySheet = false
    @State private var newOrigin = ""
    @State private var newUsername = ""
    @State private var newPassword = ""
    @State private var newNote = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if filtered.isEmpty {
                    ContentUnavailableView(
                        L10n.t("暂无保存的密码", "No Saved Passwords"),
                        systemImage: "key.viewfinder",
                        description: Text(L10n.t("点击右上角 + 可手动添加账号密码，或登录网站自动保存", "Tap + above to add manually or save automatically on sign-in"))
                    )
                } else {
                    ForEach(filtered) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                FaviconView(urlString: item.origin, title: item.origin, size: 22, cornerRadius: 5)
                                Text(item.origin).font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Spacer()
                                if copiedFeedbackId == item.id {
                                    Text(L10n.t("已复制", "Copied"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.green)
                                }
                                Button(unlockedIds.contains(item.id) ? L10n.t("复制密码", "Copy") : L10n.t("解锁查看", "Reveal")) {
                                    authenticateAndReveal(item)
                                }
                                .font(.caption.weight(.bold))
                                .buttonStyle(.borderless)
                            }

                            HStack {
                                Text(item.username.isEmpty ? L10n.t("无用户名", "No username") : item.username)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if !item.username.isEmpty {
                                    Button {
                                        UIPasteboard.general.string = item.username
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        copiedFeedbackId = item.id
                                    } label: {
                                        Label(L10n.t("复制账号", "Copy User"), systemImage: "person.crop.square")
                                            .font(.caption2.weight(.medium))
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }

                            if unlockedIds.contains(item.id) {
                                Text(item.password)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.blue)
                                    .textSelection(.enabled)
                            }
                            if let note = item.note, !note.isEmpty {
                                Text(note)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                deletePasswordItem(item)
                            } label: {
                                Label(L10n.t("删除", "Delete"), systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .searchable(text: $search)
            .keyboardType(.default)
            .submitLabel(.search)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .navigationTitle(L10n.t("加密密码库", "Password Vault"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        newOrigin = ""
                        newUsername = ""
                        newPassword = ""
                        newNote = ""
                        showAddEntrySheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showAddEntrySheet) {
                NavigationStack {
                    Form {
                        Section(L10n.t("网站与账号", "Site & Credentials")) {
                            TextField(L10n.t("网站域名或网址（如 github.com）", "Website or domain (e.g. github.com)"), text: $newOrigin)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .keyboardType(.URL)
                            TextField(L10n.t("用户名 / 邮箱", "Username / Email"), text: $newUsername)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                            SecureField(L10n.t("密码", "Password"), text: $newPassword)
                            TextField(L10n.t("备注（可选）", "Note (optional)"), text: $newNote)
                        }
                    }
                    .navigationTitle(L10n.t("新增密码条目", "Add Password"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L10n.t("取消", "Cancel")) { showAddEntrySheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L10n.t("保存", "Save")) {
                                saveNewPasswordEntry()
                            }
                            .disabled(newOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newPassword.isEmpty)
                        }
                    }
                }
            }
        }
    }

    private var filtered: [PasswordEntry] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return syncEngine.passwords }
        return syncEngine.passwords.filter { $0.origin.lowercased().contains(q) || $0.username.lowercased().contains(q) }
    }

    private func deletePasswordItem(_ item: PasswordEntry) {
        syncEngine.recordDeletedPassword(item)
        syncEngine.notifyScopeDirty("passwords")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func saveNewPasswordEntry() {
        var normalizedOrigin = newOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedOrigin.contains("://") {
            normalizedOrigin = "https://\(normalizedOrigin)"
        }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let entry = PasswordEntry(
            id: UUID().uuidString,
            origin: normalizedOrigin,
            username: newUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            password: newPassword,
            note: newNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : newNote.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: nowMs,
            updatedAt: nowMs
        )
        syncEngine.markPasswordChanged(entry)
        syncEngine.notifyScopeDirty("passwords")
        showAddEntrySheet = false
    }

    private func authenticateAndReveal(_ item: PasswordEntry) {
        if unlockedIds.contains(item.id) {
            UIPasteboard.general.string = item.password
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            copiedFeedbackId = item.id
            return
        }
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L10n.t("解锁密码库条目", "Unlock password entry")) { ok, _ in
                guard ok else { return }
                Task { @MainActor in
                    unlockedIds.insert(item.id)
                    UIPasteboard.general.string = item.password
                    copiedFeedbackId = item.id
                }
            }
        } else {
            unlockedIds.insert(item.id)
            UIPasteboard.general.string = item.password
            copiedFeedbackId = item.id
        }
    }
}

// MARK: - Media Sniffer Sheet

struct SnifferSheetView: View {
    let tab: BrowserTab?
    @State private var feedback: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let msg = feedback {
                    Text(msg).font(.caption).foregroundStyle(.blue)
                }
                if let items = tab?.sniffedMedia, !items.isEmpty {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.mediaExt.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14), in: Capsule())
                                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            }
                            Text(item.url).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            HStack {
                                Button(L10n.t("下载到相册/文件", "Save Media")) {
                                    Task {
                                        let (_, status) = await BackgroundMediaController.downloadAndSaveMedia(urlString: item.url)
                                        feedback = status
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button(L10n.t("复制直链", "Copy URL")) {
                                    UIPasteboard.general.string = item.url
                                    feedback = L10n.t("已复制媒体链接", "Copied URL")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                } else {
                    Text(L10n.t("当前网页尚未捕获 .mp4 / .m3u8 媒体资源。", "No media resources captured yet."))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(L10n.t("媒体嗅探", "Media Sniffer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("关闭", "Done")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Mobile DevTools Bottom Sheet

struct MobileDevToolsSheetView: View {
    let tab: BrowserTab?
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var handoffService: HandoffService
    @ObservedObject var tabManager: TabManager

    @State private var selectedTab = 0
    @State private var storageText = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let activeTab = tab {
            MobileDevToolsContent(
                tab: activeTab,
                syncEngine: syncEngine,
                handoffService: handoffService,
                tabManager: tabManager,
                selectedTab: $selectedTab,
                storageText: $storageText,
                onDismiss: { dismiss() }
            )
            .onAppear { tabManager.setDevToolsActive(true) }
            .onDisappear { tabManager.setDevToolsActive(false) }
        } else {
            NavigationStack {
                ContentUnavailableView(
                    L10n.t("无活动标签页", "No Active Tab"),
                    systemImage: "wrench.and.screwdriver"
                )
                .navigationTitle("Mobile DevTools")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.t("完成", "Done")) { dismiss() }
                    }
                }
            }
        }
    }
}

private struct MobileDevToolsContent: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var handoffService: HandoffService
    @ObservedObject var tabManager: TabManager
    @Binding var selectedTab: Int
    @Binding var storageText: String
    let onDismiss: () -> Void

    var body: some View {
        let _ = tab.devToolsRevision
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $selectedTab) {
                    Text("Console (\(tab.consoleLogs.count))").tag(0)
                    Text("Network (\(tab.networkLogs.count))").tag(1)
                    Text("Storage").tag(2)
                }
                .pickerStyle(.segmented)
                .padding()

                if selectedTab == 0 {
                    List(tab.consoleLogs) { log in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(log.level.uppercased()).font(.caption2.bold()).foregroundStyle(log.level == "error" ? .red : .blue)
                            Text(log.message).font(.caption.monospaced())
                        }
                    }
                } else if selectedTab == 1 {
                    List(tab.networkLogs) { req in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("\(req.method) \(req.status)").font(.caption2.bold())
                                    .foregroundStyle(req.status >= 400 || req.status == 0 ? .red : .green)
                                Spacer()
                                Text("\(req.durationMs)ms").font(.caption2).foregroundStyle(.secondary)
                            }
                            Text(req.url).font(.caption2.monospaced()).lineLimit(2)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Button(L10n.t("读取 Cookie / LocalStorage", "Inspect Storage")) {
                                fetchStorage()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(L10n.t("加密推送至桌面", "Push to Desktop")) {
                                Task {
                                    guard !storageText.isEmpty else { return }
                                    let ok = await handoffService.push(kind: "clipboard", title: "Session Storage", url: tab.urlString, text: storageText, syncEngine: syncEngine)
                                    tabManager.showToast(ok ? L10n.t("已通过零知识通道推送至桌面", "Pushed encrypted storage") : L10n.t("需先登录 Prism Account", "Sign in required"))
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal)

                        ScrollView {
                            Text(storageText.isEmpty ? L10n.t("点击上方按钮提取当前站点 Cookie 与 LocalStorage...", "Tap Inspect Storage above...") : storageText)
                                .font(.caption.monospaced())
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .navigationTitle("Mobile DevTools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { onDismiss() }
                }
            }
            .onAppear { fetchStorage() }
        }
    }

    private func fetchStorage() {
        let js = """
        JSON.stringify({ cookie: document.cookie, localStorage: Object.assign({}, window.localStorage) }, null, 2);
        """
        tab.webView?.evaluateJavaScript(js) { res, _ in
            if let s = res as? String {
                Task { @MainActor in storageText = s }
            }
        }
    }
}

// MARK: - Reader Mode Sheet

struct ReaderModeSheetView: View {
    @ObservedObject var tabManager: TabManager
    @Environment(\.dismiss) private var dismiss

    enum ReaderTheme: String, CaseIterable, Identifiable {
        case paper, sepia, dark
        var id: String { rawValue }
        var bg: Color {
            switch self {
            case .paper: return Color(red: 1.0, green: 0.992, blue: 0.976)
            case .sepia: return Color(red: 0.965, green: 0.933, blue: 0.859)
            case .dark: return Color(red: 0.094, green: 0.102, blue: 0.118)
            }
        }
        var fg: Color {
            switch self {
            case .paper, .sepia: return Color(red: 0.13, green: 0.14, blue: 0.16)
            case .dark: return Color(red: 0.89, green: 0.90, blue: 0.92)
            }
        }
        var label: String {
            switch self {
            case .paper: return L10n.t("纯净白", "Paper")
            case .sepia: return L10n.t("护眼黄", "Sepia")
            case .dark: return L10n.t("夜间黑", "Dark")
            }
        }
    }

    @State private var article: ReaderArticle?
    @State private var isLoading = true
    @State private var fontSize: Double = 17
    @State private var theme: ReaderTheme = .paper

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.t("正在提取正文排版...", "Extracting article..."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let article, !article.paragraphs.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(article.siteHost)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(theme == .dark ? .gray : .secondary)
                                Text(article.title)
                                    .font(.system(size: fontSize + 7, weight: .bold, design: .serif))
                                    .foregroundStyle(theme.fg)
                                if !article.byline.isEmpty {
                                    Text(article.byline)
                                        .font(.caption)
                                        .foregroundStyle(theme == .dark ? .gray : .secondary)
                                }
                            }
                            Divider()
                            ForEach(Array(article.paragraphs.enumerated()), id: \.offset) { _, p in
                                Text(p)
                                    .font(.system(size: fontSize, design: .serif))
                                    .lineSpacing(fontSize * 0.42)
                                    .foregroundStyle(theme.fg)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 20)
                    }
                    .background(theme.bg.ignoresSafeArea())
                } else {
                    ContentUnavailableView(
                        L10n.t("当前页面暂无可提取的正文", "No Readable Article Found"),
                        systemImage: "doc.plaintext",
                        description: Text(L10n.t("请先打开文章、博客或新闻详情页再启用阅读模式。", "Open an article or blog post to read cleanly."))
                    )
                }
            }
            .navigationTitle(L10n.t("阅读模式", "Reader"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { fontSize = max(14, fontSize - 1) } label: { Text("A-").font(.subheadline.weight(.semibold)) }
                    Button { fontSize = min(26, fontSize + 1) } label: { Text("A+").font(.subheadline.weight(.semibold)) }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $theme) {
                        ForEach(ReaderTheme.allCases) { t in
                            Text(t.label).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
            .onAppear {
                if tabManager.isEffectiveAppDark { theme = .dark }
                tabManager.extractReaderArticle { extracted in
                    self.article = extracted
                    self.isLoading = false
                }
            }
        }
    }
}

// MARK: - Downloads Sheet

struct DownloadsSheetView: View {
    @ObservedObject var tabManager: TabManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if tabManager.downloads.isEmpty {
                    ContentUnavailableView(
                        L10n.t("暂无下载记录", "No Downloads Yet"),
                        systemImage: "arrow.down.circle",
                        description: Text(L10n.t("浏览网页触发文件下载时，会在此自动接管并保存。", "File downloads triggered in webpages appear here."))
                    )
                } else {
                    List {
                        ForEach(tabManager.downloads) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.filename)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    if item.status == .downloading {
                                        ProgressView()
                                            .scaleEffect(0.8)
                                    } else if item.status == .completed, let fileURL = item.localURL {
                                        ShareLink(item: fileURL) {
                                            Image(systemName: "square.and.arrow.up")
                                                .font(.subheadline)
                                        }
                                    } else if item.status == .failed {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.red)
                                    }
                                }
                                HStack {
                                    Text(statusText(item))
                                        .font(.caption)
                                        .foregroundStyle(item.status == .failed ? .red : .secondary)
                                    Spacer()
                                    if item.byteCount > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                if let url = tabManager.downloads[idx].localURL {
                                    try? FileManager.default.removeItem(at: url)
                                }
                            }
                            tabManager.downloads.remove(atOffsets: offsets)
                        }
                    }
                }
            }
            .navigationTitle(L10n.t("下载管理", "Downloads"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !tabManager.downloads.isEmpty {
                        Button(role: .destructive) {
                            for d in tabManager.downloads {
                                if let url = d.localURL { try? FileManager.default.removeItem(at: url) }
                            }
                            tabManager.downloads.removeAll()
                        } label: {
                            Text(L10n.t("清空", "Clear"))
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func statusText(_ item: DownloadRecord) -> String {
        switch item.status {
        case .downloading: return L10n.t("下载中...", "Downloading...")
        case .completed: return L10n.t("已保存 · 点击右侧可分享至“文件”", "Saved · Share to Files")
        case .failed: return item.errorMessage ?? L10n.t("下载失败", "Download failed")
        }
    }
}

// MARK: - Bookmarks & History Sheet

struct BookmarksHistorySheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager

    @State private var segment: Int = 0
    @State private var search: String = ""
    @State private var showClearConfirm = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    Text(L10n.t("书签 (\(urlBookmarks.count))", "Bookmarks (\(urlBookmarks.count))")).tag(0)
                    Text(L10n.t("历史记录 (\(syncEngine.history.count))", "History (\(syncEngine.history.count))")).tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                List {
                    if segment == 0 {
                        if filteredBookmarks.isEmpty {
                            ContentUnavailableView(
                                L10n.t("暂无书签", "No Bookmarks"),
                                systemImage: "star",
                                description: Text(L10n.t("在菜单点击“收藏”即可跨设备云同步书签", "Bookmark any page from Menu to sync across devices"))
                            )
                        } else {
                            ForEach(filteredBookmarks) { bm in
                                Button {
                                    if let url = URL(string: bm.url) {
                                        tabManager.createTab(url: url, activate: true)
                                        dismiss()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        FaviconView(urlString: bm.url, title: bm.title, size: 28, cornerRadius: 7)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(bm.title.isEmpty ? bm.url : bm.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(SmartOmniboxEngine.hostOnly(bm.url).isEmpty ? bm.url : SmartOmniboxEngine.hostOnly(bm.url))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.up.forward")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        syncEngine.recordDeletedBookmark(bm)
                                        syncEngine.notifyScopeDirty("bookmarks")
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    } label: {
                                        Label(L10n.t("删除", "Delete"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    } else {
                        if filteredHistory.isEmpty {
                            ContentUnavailableView(
                                L10n.t("暂无浏览历史", "No History"),
                                systemImage: "clock",
                                description: Text(L10n.t("你访问过的网页会加密同步到此列表", "Visited pages appear here and sync encrypted"))
                            )
                        } else {
                            ForEach(filteredHistory) { item in
                                Button {
                                    if let url = URL(string: item.url) {
                                        tabManager.createTab(url: url, activate: true)
                                        dismiss()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        FaviconView(urlString: item.url, title: item.title, size: 28, cornerRadius: 7)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title.isEmpty ? item.url : item.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                Text(SmartOmniboxEngine.hostOnly(item.url).isEmpty ? item.url : SmartOmniboxEngine.hostOnly(item.url))
                                                    .lineLimit(1)
                                                Text("·")
                                                Text(relativeVisitTime(item.visitedAt))
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        syncEngine.recordDeletedHistory(item)
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    } label: {
                                        Label(L10n.t("删除", "Delete"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .searchable(text: $search, prompt: Text(L10n.t("搜索标题或网址", "Search title or URL")))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .navigationTitle(L10n.t("书签与历史记录", "Bookmarks & History"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if segment == 1 && !syncEngine.history.isEmpty {
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Text(L10n.t("清空历史", "Clear"))
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
            }
            .confirmationDialog(
                L10n.t("清空全部浏览历史记录？", "Clear all browsing history?"),
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button(L10n.t("清空历史记录", "Clear All History"), role: .destructive) {
                    syncEngine.recordClearedHistory()
                }
                Button(L10n.t("取消", "Cancel"), role: .cancel) {}
            }
        }
    }

    private var urlBookmarks: [BookmarkItem] {
        syncEngine.bookmarks.filter { ($0.type ?? "url") != "folder" && !$0.url.isEmpty }
    }

    private var filteredBookmarks: [BookmarkItem] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let list = urlBookmarks
        guard !q.isEmpty else { return list }
        return list.filter { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }
    }

    private var filteredHistory: [HistoryItem] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return syncEngine.history }
        return syncEngine.history.filter { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .short
        return fmt
    }()

    private func relativeVisitTime(_ ms: Double) -> String {
        let dt = Date(timeIntervalSince1970: ms / 1000.0)
        return Self.relativeFormatter.localizedString(for: dt, relativeTo: Date())
    }
}

struct UserscriptsSheetView: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager
    @Environment(\.dismiss) private var dismiss

    @State private var segment = 0
    @State private var showUserscriptsCompat = false
    @State private var activePlugin: SidebarPluginItem?
    @State private var showingEditor = false
    @State private var editorError: String?
    @State private var draftPluginHtml = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <script type="application/prism-manifest+json">
  {
    "id": "my-ios-pc-plugin",
    "name": "我的跨端插件",
    "version": "1.0.0",
    "icon": "🧩",
    "permissions": ["net", "clipboard.read", "clipboard.write", "storage", "toast"]
  }
  </script>
</head>
<body>
  <div class="prism-app">
    <div class="prism-card">
      <p class="prism-muted">PC 与 iOS 通用 Prism 插件</p>
      <button id="btn" class="prism-btn prism-btn-primary">测试 Toast</button>
    </div>
  </div>
  <script>
    document.getElementById('btn').onclick = () => prismPlugin.ui.toast('Hello from Prism!', 'success');
  </script>
</body>
</html>
"""
    @State private var draftCode = """
// ==UserScript==
// @name         Prism Mobile & PC Helper
// @namespace    https://prism.zzaoo.com/scripts/custom
// @version      1.0.0
// @match        https://*/*
// @grant        GM_addStyle
// @run-at       document-idle
// @noframes
// ==/UserScript==

(function () {
  'use strict';
})();
"""

    private var activeProfileId: String {
        tabManager.activeTab?.profileId ?? "default"
    }

    var body: some View {
        NavigationStack {
            List {
                if !syncEngine.userscripts.isEmpty || showUserscriptsCompat {
                    Section {
                        Picker("", selection: $segment) {
                            Text(L10n.t("Prism 扩展 (\(syncEngine.sidebarPlugins.count))", "Extensions (\(syncEngine.sidebarPlugins.count))")).tag(0)
                            Text(L10n.t("篡改猴 (\(syncEngine.userscripts.count))", "Tampermonkey (\(syncEngine.userscripts.count))")).tag(1)
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    }
                }

                if segment == 0 {
                    if !tabManager.activeTabMenuCommands.isEmpty {
                        Section(L10n.t("当前页脚本命令", "Page Script Commands")) {
                            ForEach(tabManager.activeTabMenuCommands) { cmd in
                                Button {
                                    tabManager.invokeUserscriptMenuCommand(cmd.menuId)
                                    dismiss()
                                } label: {
                                    HStack {
                                        Text(cmd.caption)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text(cmd.scriptName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if syncEngine.sidebarPlugins.isEmpty {
                        Section {
                            Text(L10n.t("暂无扩展程序，点击右上角 + 粘贴 .prism.html 或等待电脑端同步。", "No extensions yet. Tap + to paste .prism.html or sync from Desktop."))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section(L10n.t("已安装扩展", "Installed Extensions")) {
                            ForEach(syncEngine.sidebarPlugins) { pl in
                                let profileDisabled = pl.disabledProfileIds?.contains(activeProfileId) == true
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 10) {
                                        Text((pl.manifest.icon?.isEmpty == false) ? pl.manifest.icon! : "🧩")
                                            .font(.title3)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(pl.manifest.name)
                                                    .font(.headline)
                                                if pl.manifest.permissions.contains(where: { $0.hasPrefix("kernel.") }) {
                                                    Button {
                                                        syncEngine.setSidebarPluginKernelGrant(id: pl.id, granted: !(pl.kernelGranted == true))
                                                    } label: {
                                                        Text(pl.kernelGranted == true
                                                            ? L10n.t("⚡ 内核已授权", "⚡ Kernel On")
                                                            : L10n.t("🔒 内核未授权", "🔒 Kernel Off"))
                                                            .font(.caption2.weight(.semibold))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(pl.kernelGranted == true ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.14))
                                                            .foregroundStyle(pl.kernelGranted == true ? Color.orange : Color.secondary)
                                                            .clipShape(Capsule())
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                            Text("v\(pl.manifest.version) · \(pl.manifest.permissions.joined(separator: ", "))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Toggle("", isOn: Binding(
                                            get: { pl.enabled },
                                            set: { _ in syncEngine.toggleSidebarPlugin(id: pl.id) }
                                        ))
                                        .labelsHidden()
                                    }
                                    HStack(spacing: 10) {
                                        Button {
                                            activePlugin = pl
                                        } label: {
                                            Label(L10n.t("打开运行", "Open"), systemImage: "play.fill")
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.indigo)
                                                .foregroundStyle(.white)
                                                .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            syncEngine.toggleSidebarPluginForProfile(id: pl.id, profileId: activeProfileId)
                                        } label: {
                                            Text(profileDisabled
                                                ? L10n.t("本环境停用", "Muted here")
                                                : L10n.t("本环境启用", "Active here"))
                                                .font(.caption2)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(profileDisabled ? Color.secondary.opacity(0.15) : Color.indigo.opacity(0.15))
                                                .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        Spacer()

                                        Button(role: .destructive) {
                                            syncEngine.deleteSidebarPlugin(id: pl.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }

                    if syncEngine.userscripts.isEmpty && !showUserscriptsCompat {
                        Section {
                            Button {
                                showUserscriptsCompat = true
                                segment = 1
                            } label: {
                                HStack {
                                    Label(L10n.t("可选兼容：篡改猴脚本 (.user.js)", "Optional Compat: Tampermonkey (.user.js)"), systemImage: "puzzlepiece.extension")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        Label(
                            L10n.t(
                                "社区油猴兼容模式（.user.js），与桌面端加密双向同步。",
                                "Community Userscripts (.user.js) sync encrypted with Desktop."
                            ),
                            systemImage: "arrow.triangle.2.circlepath.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }

                    if syncEngine.userscripts.isEmpty {
                        Section {
                            Text(L10n.t("暂无油猴脚本，点击右上角 + 新建或等待电脑端同步。", "No userscripts yet. Tap + or sync from Desktop."))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section(L10n.t("已安装脚本 (\(syncEngine.userscripts.count))", "Installed (\(syncEngine.userscripts.count))")) {
                            ForEach(syncEngine.userscripts) { item in
                                let profileDisabled = item.disabledProfileIds?.contains(activeProfileId) == true
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.meta.name)
                                                .font(.headline)
                                            Text("v\(item.meta.version) · \(item.meta.matches.first ?? "*")")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Toggle("", isOn: Binding(
                                            get: { item.enabled },
                                            set: { _ in syncEngine.toggleUserscript(id: item.id) }
                                        ))
                                        .labelsHidden()
                                    }
                                    HStack(spacing: 12) {
                                        Button {
                                            syncEngine.toggleUserscriptForProfile(id: item.id, profileId: activeProfileId)
                                        } label: {
                                            Text(profileDisabled
                                                ? L10n.t("当前环境已停用", "Muted in profile")
                                                : L10n.t("当前环境启用中", "Active in profile"))
                                                .font(.caption2)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(profileDisabled ? Color.secondary.opacity(0.15) : Color.indigo.opacity(0.15))
                                                .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        Spacer()

                                        Button(role: .destructive) {
                                            syncEngine.deleteUserscript(id: item.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle(L10n.t("扩展程序", "Extensions"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.t("完成", "Done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editorError = nil
                        showingEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(item: $activePlugin) { pl in
                SidebarPluginRunnerSheet(plugin: pl, syncEngine: syncEngine, tabManager: tabManager)
            }
            .sheet(isPresented: $showingEditor) {
                NavigationStack {
                    VStack(spacing: 8) {
                        if let editorError {
                            Text(editorError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.horizontal, 12)
                        }
                        TextEditor(text: segment == 0 ? $draftPluginHtml : $draftCode)
                            .font(.system(.caption, design: .monospaced))
                            .padding(12)
                    }
                    .navigationTitle(segment == 0 ? L10n.t("粘贴 .prism.html 插件", "Paste .prism.html Plugin") : L10n.t("新建油猴脚本", "New Userscript"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L10n.t("取消", "Cancel")) { showingEditor = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L10n.t("保存", "Save")) {
                                if segment == 0 {
                                    do {
                                        try syncEngine.saveSidebarPluginHtml(draftPluginHtml)
                                        showingEditor = false
                                    } catch {
                                        editorError = error.localizedDescription
                                    }
                                } else {
                                    syncEngine.saveUserscript(code: draftCode)
                                    showingEditor = false
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
