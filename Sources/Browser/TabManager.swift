import Foundation
import LocalAuthentication
import UIKit
import WebKit

struct PersistedTabItem: Codable, Identifiable, Equatable {
    var id: UUID
    var profileId: String
    var title: String
    var urlString: String
    var isNewTab: Bool
}

private struct PersistedSessionState: Codable {
    var tabs: [PersistedTabItem]
    var activeTabId: UUID?
}

@MainActor
protocol PrismTopColorHost: AnyObject {
    func applyTopColor(_ color: UIColor, from traitCollection: UITraitCollection?)
}

@MainActor
final class BrowserTab: ObservableObject, Identifiable {
    let id: UUID
    let isPrivate: Bool
    @Published var profileId: String
    @Published var title: String = "新标签页"
    @Published var urlString: String = ""
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isNewTab: Bool = true
    @Published var isDesktopMode: Bool = false
    @Published var blockedCount: Int = 0
    @Published var isTranslated: Bool = false
    @Published var hasVideo: Bool = false
    @Published var videoPaused: Bool = true
    @Published var playbackRate: Double = 1.0
    @Published var sniffedMedia: [SniffedMediaItem] = []
    @Published var devToolsRevision: Int = 0
    @Published var matchedPasswords: [PasswordEntry] = []
    @Published var showAutofillBar: Bool = false
    @Published var pendingPasswordSave: (origin: String, username: String, password: String)?
    @Published var blockedAppJumpURL: URL?
    @Published var loadError: TabLoadError?
    @Published var snapshot: UIImage?
    @Published var webViewRevision: Int = 0

    var videoSeconds: Double = 0
    var videoDuration: Double = 0
    var consoleLogs: [ConsoleLogEntry] = []
    var networkLogs: [NetworkLogEntry] = []

    var webView: WKWebView?
    /// Back/forward list + scroll position captured when the WebView is discarded (hibernate) or
    /// read from disk at cold start; consumed by the next lazy wake instead of a fresh load.
    var pendingInteractionState: Data?
    var interactionStateDirty: Bool = false
    /// Opened by a page (`window.open` / target=_blank) — the only tabs a page may close.
    var isPopup: Bool = false
    var topBackdropColor: UIColor?
    var pendingSeekSeconds: Double? = nil
    var lastCleanedRedirectURL: String? = nil
    var lastScriptSignature: String = ""
    var lastTranslatedTargetLang: String? = nil
    var lastUserInteractionAt: TimeInterval = 0
    var lastActiveAt: TimeInterval = Date().timeIntervalSince1970
    var themeColorObservation: NSKeyValueObservation?
    var progressObservation: NSKeyValueObservation?
    var loadingObservation: NSKeyValueObservation?
    var titleObservation: NSKeyValueObservation?
    var urlObservation: NSKeyValueObservation?
    var backObservation: NSKeyValueObservation?
    var forwardObservation: NSKeyValueObservation?

    var isWithinUserGestureWindow: Bool {
        (Date().timeIntervalSince1970 - lastUserInteractionAt) <= 0.85
    }

    func markUserInteraction() {
        lastUserInteractionAt = Date().timeIntervalSince1970
    }

    init(id: UUID = UUID(), profileId: String, initialURL: URL? = nil, isPrivate: Bool = false) {
        self.id = id
        self.isPrivate = isPrivate
        self.profileId = profileId
        if let url = initialURL {
            self.isNewTab = false
            self.urlString = url.absoluteString
            self.title = url.host ?? url.absoluteString
        } else {
            self.title = L10n.t("新标签页", "New Tab")
        }
    }

    func hibernate() {
        themeColorObservation?.invalidate()
        progressObservation?.invalidate()
        loadingObservation?.invalidate()
        titleObservation?.invalidate()
        urlObservation?.invalidate()
        backObservation?.invalidate()
        forwardObservation?.invalidate()
        themeColorObservation = nil
        progressObservation = nil
        loadingObservation = nil
        titleObservation = nil
        urlObservation = nil
        backObservation = nil
        forwardObservation = nil
        if let wv = webView {
            if let state = wv.interactionState as? Data {
                pendingInteractionState = state
                interactionStateDirty = true
            }
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.configuration.userContentController.removeAllScriptMessageHandlers()
            wv.configuration.userContentController.removeAllScriptMessageHandlers(from: .defaultClient)
            wv.configuration.userContentController.removeAllScriptMessageHandlers(from: .page)
            wv.removeFromSuperview()
        }
        webView = nil
        webViewRevision += 1
        isLoading = false
        estimatedProgress = 0
        // Intentionally preserve snapshot, title, urlString, and isNewTab for zero-jank tab switcher preview & lazy wake
    }

    func teardown() {
        hibernate()
        snapshot = nil
    }
}

@MainActor
final class TabManager: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    static let standardDarkBackdropColor = UIColor(red: 0x19 / 255.0, green: 0x1A / 255.0, blue: 0x1C / 255.0, alpha: 1.0)
    static let standardLightBackdropColor = UIColor.white
    static let dynamicSystemBackdropColor = UIColor { trait in
        trait.userInterfaceStyle == .dark ? standardDarkBackdropColor : standardLightBackdropColor
    }

    @Published var tabs: [BrowserTab] = []
    @Published var selectedProfileId: String = UserDefaults.standard.string(forKey: "prism.selectedProfileId") ?? "default" {
        didSet {
            UserDefaults.standard.set(selectedProfileId, forKey: "prism.selectedProfileId")
        }
    }
    @Published var activeTabId: UUID? {
        didSet {
            refreshActiveNetworkSession()
            guard !isRestoringSession else { return }
            if let nextId = activeTabId, nextId != oldValue {
                // Userscript menu commands belong to the tab that registered them.
                let nextCommands = menuCommandsByTabId[nextId.uuidString] ?? []
                if nextCommands != activeTabMenuCommands {
                    activeTabMenuCommands = nextCommands
                }
                let targetTab = tabs.first(where: { $0.id == nextId })
                targetTab?.lastActiveAt = Date().timeIntervalSince1970
                if nextId != skipAutoLazyLoadTabId {
                    loadLazyWebViewIfNeeded(for: targetTab)
                }
                enforceBackgroundTabMemoryLimit()
            }
            scheduleSessionSave()
        }
    }
    @Published var activeToast: ToastNotice?
    @Published var recentlyClosedTabs: [PersistedTabItem] = []
    @Published var hasClipboardWebURL: Bool = false
    @Published var searchEngine: SearchEngineOption = .google {
        didSet {
            UserDefaults.standard.set(searchEngine.rawValue, forKey: "prism.searchEngine")
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var appTheme: AppTheme = .system {
        didSet {
            UserDefaults.standard.set(appTheme.rawValue, forKey: "prism.theme")
            switch appTheme {
            case .dark: StatusBarStyleManager.shared.applyWindowOverride(.dark)
            case .light: StatusBarStyleManager.shared.applyWindowOverride(.light)
            case .system: StatusBarStyleManager.shared.applyWindowOverride(.unspecified)
            }
            applyWebDarkModeToAllTabs()
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var webDarkModeFollowTheme: Bool = true {
        didSet {
            UserDefaults.standard.set(webDarkModeFollowTheme, forKey: "prism.webDarkModeFollowTheme")
            applyWebDarkModeToAllTabs()
        }
    }
    @Published var webDarkModeWhitelistHosts: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(webDarkModeWhitelistHosts).sorted(), forKey: "prism.webDarkModeWhitelistHosts")
            applyWebDarkModeToAllTabs()
        }
    }
    @Published var adblockEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(adblockEnabled, forKey: "prism.adblockEnabled")
            applyAdblockToAllTabs()
        }
    }
    @Published var blockRogueAppJumps: Bool = true {
        didSet {
            UserDefaults.standard.set(blockRogueAppJumps, forKey: "prism.blockRogueAppJumps")
            syncAppJumpShieldToAllTabs()
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var appJumpWhitelistHosts: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(appJumpWhitelistHosts).sorted(), forKey: "prism.appJumpWhitelistHosts")
            syncAppJumpShieldToAllTabs()
        }
    }
    var desktopMode: Bool {
        get { activeTab?.isDesktopMode ?? false }
        set {
            guard let tab = activeTab else { return }
            tab.isDesktopMode = newValue
            objectWillChange.send()
        }
    }
    @Published var appLanguage: AppLanguageSetting = L10n.currentSetting {
        didSet {
            L10n.currentSetting = appLanguage
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var stripTrackingParams: Bool = true {
        didSet {
            UserDefaults.standard.set(stripTrackingParams, forKey: "prism.stripTrackingParams")
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var omniboxEnterTopHitEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(omniboxEnterTopHitEnabled, forKey: "prism.omniboxEnterTopHitEnabled")
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var autoTranslateEnglish: Bool = false {
        didSet {
            UserDefaults.standard.set(autoTranslateEnglish, forKey: "prism.autoTranslateEnglish")
            if !isApplyingRemoteSettings {
                syncEngine?.notifyScopeDirty("settings")
            }
        }
    }
    @Published var translationTargetLang: String = "zh-CN" {
        didSet {
            UserDefaults.standard.set(translationTargetLang, forKey: "prism.translationTargetLang")
        }
    }
    @Published var downloads: [DownloadRecord] = [] {
        didSet {
            guard !isLoadingDownloads else { return }
            scheduleDownloadsSave()
        }
    }
    @Published var activeTabMenuCommands: [UserscriptMenuCommand] = []
    private var menuCommandsByTabId: [String: [UserscriptMenuCommand]] = [:]
    private var autoTranslateDismissedHosts = Set<String>()
    private var inFlightGeoProbeIds = Set<String>()
    private var lastGeoProbeAttemptByProfile: [String: TimeInterval] = [:]
    private var didBootstrapSession = false
    private var warmUpWebView: WKWebView?
    private var didWarmUpWebProcess = false
    private var cachedDarkStartScript: (sig: String, script: WKUserScript)?

    private static let cachedShieldOnScript = WKUserScript(
        source: AppJumpShield.antiHijackScriptSource(enabled: true),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .page
    )
    private static let cachedShieldOffScript = WKUserScript(
        source: AppJumpShield.antiHijackScriptSource(enabled: false),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .page
    )
    private static let cachedIsolatedBridgeScript = WKUserScript(
        source: MediaSnifferScripts.isolatedBridgeScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .defaultClient
    )
    private static let cachedImeHealerScript = WKUserScript(
        source: MediaSnifferScripts.imeCodeMirrorHealerSource,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: false,
        in: .page
    )
    private static let cachedDarkEndScript = WKUserScript(
        source: WebDarkModeScripts.documentEndSource(),
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true,
        in: .defaultClient
    )

    weak var syncEngine: SyncEngine?
    weak var handoffService: HandoffService?

    private static let allowWithoutAppLink = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

    private var lastClipboardChangeCount: Int = UIPasteboard.general.changeCount
    private var lastPromptedClipboard: String = ""
    private var allowedOnceJumpURL: URL?
    private var allowedOnceJumpExpiresAt: TimeInterval = 0
    private var isApplyingRemoteSettings: Bool = false
    private var isRestoringSession: Bool = false
    private var skipAutoLazyLoadTabId: UUID?
    private var sessionSaveTask: Task<Void, Never>?
    private var blockedAppBannerDismissTask: Task<Void, Never>?
    private var userscriptStorageRefreshTask: Task<Void, Never>?
    private var pendingStorageRefreshProfiles = Set<String>()
    private var systemIsDark: Bool = UITraitCollection.current.userInterfaceStyle == .dark
    private var devToolsActive: Bool = false
    private var downloadMap: [ObjectIdentifier: UUID] = [:]

    private let sessionFileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("tabs-session.json")
    }()

    private let tabStatesDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("tab-states", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let downloadsFileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("downloads.json")
    }()
    private var downloadsSaveTask: Task<Void, Never>?
    private var isLoadingDownloads = false

    override init() {
        super.init()
        loadPersistedDownloads()
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024)
        isApplyingRemoteSettings = true
        defer { isApplyingRemoteSettings = false }
        if let rawEngine = UserDefaults.standard.string(forKey: "prism.searchEngine"),
           let eng = SearchEngineOption(rawValue: rawEngine) {
            self.searchEngine = eng
        }
        if let rawTheme = UserDefaults.standard.string(forKey: "prism.theme"),
           let theme = AppTheme(rawValue: rawTheme) {
            self.appTheme = theme
        }
        if UserDefaults.standard.object(forKey: "prism.adblockEnabled") != nil {
            self.adblockEnabled = UserDefaults.standard.bool(forKey: "prism.adblockEnabled")
        }
        if UserDefaults.standard.object(forKey: "prism.blockRogueAppJumps") != nil {
            self.blockRogueAppJumps = UserDefaults.standard.bool(forKey: "prism.blockRogueAppJumps")
        } else {
            UserDefaults.standard.set(true, forKey: "prism.blockRogueAppJumps")
        }
        if let savedJumpHosts = UserDefaults.standard.stringArray(forKey: "prism.appJumpWhitelistHosts") {
            self.appJumpWhitelistHosts = Set(
                savedJumpHosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
            )
        }
        if UserDefaults.standard.object(forKey: "prism.omniboxEnterTopHitEnabled") != nil {
            self.omniboxEnterTopHitEnabled = UserDefaults.standard.bool(forKey: "prism.omniboxEnterTopHitEnabled")
        }
        if UserDefaults.standard.object(forKey: "prism.stripTrackingParams") != nil {
            self.stripTrackingParams = UserDefaults.standard.bool(forKey: "prism.stripTrackingParams")
        } else {
            UserDefaults.standard.set(true, forKey: "prism.stripTrackingParams")
        }
        if UserDefaults.standard.object(forKey: "prism.autoTranslateEnglish") != nil {
            self.autoTranslateEnglish = UserDefaults.standard.bool(forKey: "prism.autoTranslateEnglish")
        }
        if let savedTargetLang = UserDefaults.standard.string(forKey: "prism.translationTargetLang"), !savedTargetLang.isEmpty {
            self.translationTargetLang = savedTargetLang
        }
        if UserDefaults.standard.object(forKey: "prism.webDarkModeFollowTheme") != nil {
            self.webDarkModeFollowTheme = UserDefaults.standard.bool(forKey: "prism.webDarkModeFollowTheme")
        }
        if let savedHosts = UserDefaults.standard.stringArray(forKey: "prism.webDarkModeWhitelistHosts") {
            let cleaned = savedHosts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            self.webDarkModeWhitelistHosts = Set(cleaned)
        }
        BackgroundMediaController.shared.onRemoteCommand = { [weak self] action, positionSeconds in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let targetTab = self.tabs.first(where: { $0.hasVideo && !$0.videoPaused }) ?? self.activeTab,
                      let webView = targetTab.webView else { return }
                switch action {
                case "play":
                    webView.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('play');", in: nil, in: .defaultClient, completionHandler: nil)
                case "pause":
                    webView.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('pause');", in: nil, in: .defaultClient, completionHandler: nil)
                case "toggle", "togglePlay":
                    webView.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('togglePlay');", in: nil, in: .defaultClient, completionHandler: nil)
                case "seek", "seekTo":
                    let sec = max(0, positionSeconds ?? 0)
                    webView.evaluateJavaScript("window.__prismVideoControl && window.__prismVideoControl('seekTo', \(sec));", in: nil, in: .defaultClient, completionHandler: nil)
                default:
                    break
                }
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarningNotification),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
    }

    func bootstrapSessionIfNeeded() {
        guard !didBootstrapSession else { return }
        didBootstrapSession = true
        restoreSessionOrCreateDefault()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleMemoryWarningNotification() {
        hibernateAllBackgroundTabs()
    }

    private func hibernateAllBackgroundTabs() {
        for tab in tabs {
            guard tab.id != activeTabId, tab.webView != nil else { continue }
            tab.hibernate()
        }
    }

    /// Live WebView budget scaled to device RAM: six live pages on a 3 GB phone is enough to
    /// get background tabs (and sometimes the app) killed by the system.
    private static let liveTabBudget: Int = {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        if gb < 3.5 { return 3 }
        if gb < 5.5 { return 4 }
        return 6
    }()

    private func enforceBackgroundTabMemoryLimit(maxLiveTabs: Int = TabManager.liveTabBudget) {
        let liveTabs = tabs.filter { $0.webView != nil }
        guard liveTabs.count > maxLiveTabs else { return }
        let candidates = liveTabs
            .filter { tab in
                if tab.id == activeTabId { return false }
                // Exempt tabs currently playing audio/video
                if tab.hasVideo && !tab.videoPaused { return false }
                return true
            }
            .sorted { $0.lastActiveAt < $1.lastActiveAt }

        let excessCount = liveTabs.count - maxLiveTabs
        for tab in candidates.prefix(excessCount) {
            tab.hibernate()
        }
    }

    var isEffectiveAppDark: Bool {
        switch appTheme {
        case .dark:
            return true
        case .light:
            return false
        case .system:
            return systemIsDark
        }
    }

    func updateSystemDark(_ isDark: Bool) {
        guard systemIsDark != isDark else { return }
        systemIsDark = isDark
        applyWebDarkModeToAllTabs()
    }

    func normalizedHTTPHost(from url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host
    }

    var activeTabHTTPHost: String? {
        guard let tab = activeTab, !tab.isNewTab else { return nil }
        return normalizedHTTPHost(from: URL(string: tab.urlString))
    }

    var isActiveTabWebDarkWhitelisted: Bool {
        guard let host = activeTabHTTPHost else { return false }
        return webDarkModeWhitelistHosts.contains(host)
    }

    func effectiveWebDarkEnabled(for url: URL?) -> Bool {
        guard isEffectiveAppDark && webDarkModeFollowTheme else { return false }
        if let host = normalizedHTTPHost(from: url), webDarkModeWhitelistHosts.contains(host) {
            return false
        }
        return true
    }

    func toggleWebDarkWhitelistForActiveTab() {
        guard let host = activeTabHTTPHost else { return }
        if webDarkModeWhitelistHosts.contains(host) {
            webDarkModeWhitelistHosts.remove(host)
            showToast(L10n.t("已恢复此网站网页深色", "Web dark mode restored for this site"))
        } else {
            webDarkModeWhitelistHosts.insert(host)
            showToast(L10n.t("已在此网站关闭网页深色", "Web dark mode disabled for this site"))
        }
    }

    func clearWebDarkWhitelist() {
        webDarkModeWhitelistHosts.removeAll()
    }

    var isActiveTabAppJumpWhitelisted: Bool {
        guard let host = activeTabHTTPHost else { return false }
        return appJumpWhitelistHosts.contains(host)
    }

    func isHostAppJumpWhitelisted(_ url: URL?) -> Bool {
        guard let host = normalizedHTTPHost(from: url) else { return false }
        return appJumpWhitelistHosts.contains(host)
    }

    func toggleAppJumpWhitelistForActiveTab() {
        guard let host = activeTabHTTPHost else { return }
        if appJumpWhitelistHosts.contains(host) {
            appJumpWhitelistHosts.remove(host)
            showToast(L10n.t("已恢复此网站防强跳拦截", "App jump blocker restored for this site"))
        } else {
            appJumpWhitelistHosts.insert(host)
            showToast(L10n.t("已允许此网站打开外部 App", "External app opening allowed for this site"))
        }
    }

    func clearAppJumpWhitelist() {
        appJumpWhitelistHosts.removeAll()
    }

    var activeTab: BrowserTab? {
        tabs.first(where: { $0.id == activeTabId }) ?? tabs.first
    }

    var activeProfile: BrowserProfile {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let pid = activeTab?.profileId ?? selectedProfileId
        return profiles.first(where: { $0.id == pid })
            ?? profiles.first(where: { $0.id == selectedProfileId })
            ?? profiles.first
            ?? .defaultProfile
    }

    func profileFor(id: String) -> BrowserProfile {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        return profiles.first(where: { $0.id == id }) ?? .defaultProfile
    }

    /// Keeps app-level requests (translation, suggestions, favicons) on the active identity's proxy.
    private func refreshActiveNetworkSession() {
        ProfileNetworkSessions.shared.setActive(activeProfile, isPrivate: activeTab?.isPrivate ?? false)
    }

    // MARK: - Session Persistence & Lazy Tab Loading

    private func resolvedPreferredProfileId() -> String {
        let validIds = Set((syncEngine?.profiles ?? [.defaultProfile]).map(\.id))
        return validIds.contains(selectedProfileId) ? selectedProfileId : "default"
    }

    private func restoreSessionOrCreateDefault() {
        let validIds = Set((syncEngine?.profiles ?? [.defaultProfile]).map(\.id))
        if !validIds.contains(selectedProfileId) {
            selectedProfileId = "default"
        }
        if let data = try? Data(contentsOf: sessionFileURL),
           let saved = try? JSONDecoder().decode(PersistedSessionState.self, from: data),
           !saved.tabs.isEmpty {
            isRestoringSession = true
            var restored: [BrowserTab] = []
            for item in saved.tabs {
                let targetURL = item.isNewTab ? nil : URL(string: item.urlString)
                let resolvedPid = validIds.contains(item.profileId) ? item.profileId : "default"
                let tab = BrowserTab(id: item.id, profileId: resolvedPid, initialURL: targetURL)
                tab.isNewTab = item.isNewTab || targetURL == nil
                tab.urlString = item.isNewTab ? "" : item.urlString
                if !item.title.isEmpty {
                    tab.title = item.title
                }
                restored.append(tab)
            }
            self.tabs = restored
            if let savedActive = saved.activeTabId, restored.contains(where: { $0.id == savedActive }) {
                self.activeTabId = savedActive
            } else {
                self.activeTabId = restored.first?.id
            }
            var alignedBlankTab = false
            if let cur = activeTab, cur.isNewTab, cur.profileId != selectedProfileId {
                cur.profileId = selectedProfileId
                alignedBlankTab = true
            }
            isRestoringSession = false
            if alignedBlankTab {
                saveSessionImmediately()
            }
            // Only instantiate WKWebView for the visible active tab at cold launch (0ms background lazy restore)
            loadLazyWebViewIfNeeded(for: activeTab)
            refreshAutoGeoForActiveProfileIfNeeded(force: false)
            return
        }
        createTab(url: nil, profileId: resolvedPreferredProfileId(), activate: true)
    }

    func loadLazyWebViewIfNeeded(for tab: BrowserTab?) {
        guard let tab, !tab.isNewTab, tab.webView == nil,
              let url = URL(string: tab.urlString), !tab.urlString.isEmpty else {
            return
        }
        let state = tab.pendingInteractionState ?? (tab.isPrivate ? nil : readInteractionState(for: tab.id))
        guard let state else {
            load(url: url, in: tab)
            return
        }
        // Restore the whole back/forward list and scroll position instead of a cold reload.
        let profile = profileFor(id: tab.profileId)
        ensureAutoGeoAlignedIfNeeded(for: profile, force: false)
        let webView = ensureWebView(for: tab)
        tab.pendingInteractionState = nil
        tab.loadError = nil
        applyWebDarkAppearance(to: webView, url: url)
        webView.interactionState = state
        // Undecodable/foreign state leaves the WebView empty: fall back to a normal load.
        Task { @MainActor [weak self, weak tab, weak webView] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, let tab, let webView, tab.webView === webView,
                  webView.url == nil, !webView.isLoading, webView.backForwardList.currentItem == nil else { return }
            self.load(url: url, in: tab)
        }
    }

    // MARK: - Download records persistence

    private struct PersistedDownloadRecord: Codable {
        var id: UUID
        var filename: String
        var sourceURL: String
        /// Path relative to the Downloads folder (the container path changes across updates).
        var relativePath: String?
        var byteCount: Int64
        var status: String
        var errorMessage: String?
        var createdAt: Date
    }

    private func loadPersistedDownloads() {
        guard let data = try? Data(contentsOf: downloadsFileURL),
              let saved = try? JSONDecoder().decode([PersistedDownloadRecord].self, from: data) else { return }
        let dir = DownloadPaths.downloadsDirectory
        var records: [DownloadRecord] = []
        for item in saved {
            let local = item.relativePath.map { dir.appendingPathComponent($0) }
            var status = DownloadRecord.DownloadStatus(rawValue: item.status) ?? .failed
            var err = item.errorMessage
            if status == .downloading {
                // The app was terminated mid-download; WKDownload/URLSession tasks do not survive that.
                status = .failed
                err = L10n.t("下载已中断", "Download interrupted")
            }
            if status == .completed {
                guard let local, FileManager.default.fileExists(atPath: local.path) else { continue }
            }
            records.append(DownloadRecord(
                id: item.id,
                filename: item.filename,
                sourceURL: item.sourceURL,
                localURL: status == .completed ? local : nil,
                byteCount: item.byteCount,
                status: status,
                errorMessage: err,
                createdAt: item.createdAt
            ))
        }
        isLoadingDownloads = true
        downloads = records
        isLoadingDownloads = false
    }

    private func scheduleDownloadsSave() {
        downloadsSaveTask?.cancel()
        downloadsSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.saveDownloadsNow()
        }
    }

    func saveDownloadsNow() {
        downloadsSaveTask?.cancel()
        downloadsSaveTask = nil
        let dir = DownloadPaths.downloadsDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let items = downloads.filter { !$0.isPrivate }.prefix(300).map { rec -> PersistedDownloadRecord in
            var rel: String?
            if let local = rec.localURL?.standardizedFileURL.resolvingSymlinksInPath().path, local.hasPrefix(dir + "/") {
                rel = String(local.dropFirst(dir.count + 1))
            }
            return PersistedDownloadRecord(
                id: rec.id,
                filename: rec.filename,
                sourceURL: rec.sourceURL,
                relativePath: rel,
                byteCount: rec.byteCount,
                status: rec.status.rawValue,
                errorMessage: rec.errorMessage,
                createdAt: rec.createdAt
            )
        }
        guard let data = try? JSONEncoder().encode(Array(items)) else { return }
        let url = downloadsFileURL
        DispatchQueue.global(qos: .utility).async {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func interactionStateURL(for id: UUID) -> URL {
        tabStatesDirectory.appendingPathComponent("\(id.uuidString).state")
    }

    private func readInteractionState(for id: UUID) -> Data? {
        try? Data(contentsOf: interactionStateURL(for: id))
    }

    /// Writes back/forward state for live (or freshly hibernated) normal tabs and prunes
    /// files of tabs that no longer exist. Private tabs are never written to disk.
    private func persistInteractionStates(for normalTabs: [BrowserTab]) {
        var writes: [(URL, Data)] = []
        for tab in normalTabs {
            if let wv = tab.webView, let state = wv.interactionState as? Data {
                writes.append((interactionStateURL(for: tab.id), state))
            } else if tab.interactionStateDirty, let state = tab.pendingInteractionState {
                writes.append((interactionStateURL(for: tab.id), state))
            }
            tab.interactionStateDirty = false
        }
        let keep = Set(normalTabs.map { "\($0.id.uuidString).state" })
        let dir = tabStatesDirectory
        DispatchQueue.global(qos: .utility).async {
            for (url, data) in writes {
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in existing where !keep.contains(name) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    func scheduleSessionSave() {
        guard !isRestoringSession else { return }
        sessionSaveTask?.cancel()
        sessionSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.saveSessionImmediately()
        }
    }

    func saveSessionImmediately() {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        let normal = tabs.filter { !$0.isPrivate }
        let items = normal.map { tab in
            PersistedTabItem(
                id: tab.id,
                profileId: tab.profileId,
                title: tab.title,
                urlString: tab.urlString,
                isNewTab: tab.isNewTab
            )
        }
        let persistedActiveId: UUID? = {
            if let active = activeTab, !active.isPrivate {
                return active.id
            }
            if let sameProfile = normal
                .filter({ $0.profileId == selectedProfileId })
                .max(by: { $0.lastActiveAt < $1.lastActiveAt }) {
                return sameProfile.id
            }
            return normal.max(by: { $0.lastActiveAt < $1.lastActiveAt })?.id ?? items.first?.id
        }()
        let state = PersistedSessionState(tabs: items, activeTabId: persistedActiveId)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: sessionFileURL, options: .atomic)
        }
        persistInteractionStates(for: normal)
    }

    private func recordClosedTabIfEligible(_ tab: BrowserTab) {
        guard !tab.isPrivate, !tab.isNewTab, !tab.urlString.isEmpty else { return }
        let entry = PersistedTabItem(
            id: tab.id,
            profileId: tab.profileId,
            title: tab.title,
            urlString: tab.urlString,
            isNewTab: false
        )
        recentlyClosedTabs.removeAll { $0.urlString == entry.urlString }
        recentlyClosedTabs.insert(entry, at: 0)
        if recentlyClosedTabs.count > 5 {
            recentlyClosedTabs = Array(recentlyClosedTabs.prefix(5))
        }
    }

    func restoreLastClosedTab() {
        guard !recentlyClosedTabs.isEmpty else { return }
        let entry = recentlyClosedTabs.removeFirst()
        let url = URL(string: entry.urlString)
        let restored = createTab(url: url, profileId: entry.profileId, activate: true)
        if !entry.title.isEmpty {
            restored.title = entry.title
        }
    }

    var normalTabs: [BrowserTab] {
        tabs.filter { !$0.isPrivate }
    }

    var privateTabs: [BrowserTab] {
        tabs.filter { $0.isPrivate }
    }

    func warmUpWebProcessIfNeeded() {
        guard !didWarmUpWebProcess else { return }
        didWarmUpWebProcess = true
        guard tabs.allSatisfy({ $0.webView == nil }) else { return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore.default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.loadHTMLString("<!doctype html><html></html>", baseURL: nil)
        warmUpWebView = wv
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.warmUpWebView = nil
        }
    }

    @discardableResult
    func createTab(url: URL? = nil, profileId: String? = nil, isPrivate: Bool = false, activate: Bool = true, seekSeconds: Double? = nil) -> BrowserTab {
        if activate {
            captureActiveSnapshot()
        }
        let validIds = Set((syncEngine?.profiles ?? [.defaultProfile]).map(\.id))
        let requestedPid = profileId.flatMap { validIds.contains($0) ? $0 : nil }
        let pid = requestedPid ?? resolvedPreferredProfileId()
        let tab = BrowserTab(profileId: pid, initialURL: url, isPrivate: isPrivate)
        tabs.append(tab)
        if activate {
            if requestedPid != nil, selectedProfileId != pid {
                selectedProfileId = pid
            }
            skipAutoLazyLoadTabId = tab.id
            activeTabId = tab.id
            skipAutoLazyLoadTabId = nil
        }
        if let url {
            load(url: url, in: tab, seekSeconds: seekSeconds)
        }
        if requestedPid != nil && activate {
            saveSessionImmediately()
        } else {
            scheduleSessionSave()
        }
        return tab
    }

    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasPrivate = tabs[idx].isPrivate
        recordClosedTabIfEligible(tabs[idx])
        tabs[idx].teardown()
        tabs.remove(at: idx)
        menuCommandsByTabId.removeValue(forKey: id.uuidString)
        if wasPrivate && !tabs.contains(where: { $0.isPrivate }) {
            Task { await ProfileDataStoreRegistry.shared.resetPrivateDataStore() }
        }
        if tabs.isEmpty {
            createTab(url: nil, profileId: resolvedPreferredProfileId(), isPrivate: wasPrivate, activate: true)
            return
        }
        if activeTabId == id {
            let preferredPid = resolvedPreferredProfileId()
            if let sameProfileTab = tabs
                .filter({ $0.profileId == preferredPid && $0.isPrivate == wasPrivate })
                .max(by: { $0.lastActiveAt < $1.lastActiveAt }) {
                activeTabId = sameProfileTab.id
            } else {
                let nextIdx = min(idx, tabs.count - 1)
                activeTabId = tabs[nextIdx].id
            }
        }
        scheduleSessionSave()
    }

    private func pruneMenuCommandsForClosedTabs() {
        let liveIds = Set(tabs.map { $0.id.uuidString })
        menuCommandsByTabId = menuCommandsByTabId.filter { liveIds.contains($0.key) }
    }

    func closeAllPrivateTabs() {
        let fallbackProfileId = resolvedPreferredProfileId()
        for tab in tabs where tab.isPrivate {
            tab.teardown()
        }
        tabs.removeAll { $0.isPrivate }
        pruneMenuCommandsForClosedTabs()
        Task { await ProfileDataStoreRegistry.shared.resetPrivateDataStore() }
        if tabs.isEmpty {
            createTab(url: nil, profileId: fallbackProfileId, isPrivate: false, activate: true)
            return
        }
        if activeTab == nil {
            activeTabId = tabs.first?.id
        }
        scheduleSessionSave()
    }

    func closeOtherTabs(keeping keepId: UUID) {
        let hadPrivate = tabs.contains(where: { $0.isPrivate })
        let fallbackProfileId = resolvedPreferredProfileId()
        for tab in tabs where tab.id != keepId {
            recordClosedTabIfEligible(tab)
            tab.teardown()
        }
        tabs.removeAll { $0.id != keepId }
        pruneMenuCommandsForClosedTabs()
        if hadPrivate && !tabs.contains(where: { $0.isPrivate }) {
            Task { await ProfileDataStoreRegistry.shared.resetPrivateDataStore() }
        }
        if tabs.isEmpty {
            createTab(url: nil, profileId: fallbackProfileId, activate: true)
            return
        }
        activeTabId = keepId
        scheduleSessionSave()
    }

    func closeAllTabs() {
        let hadPrivate = tabs.contains(where: { $0.isPrivate })
        let fallbackProfileId = resolvedPreferredProfileId()
        for tab in tabs {
            recordClosedTabIfEligible(tab)
            tab.teardown()
        }
        tabs.removeAll()
        pruneMenuCommandsForClosedTabs()
        if hadPrivate {
            Task { await ProfileDataStoreRegistry.shared.resetPrivateDataStore() }
        }
        createTab(url: nil, profileId: fallbackProfileId, activate: true)
    }

    func switchTab(byOffset offset: Int) {
        guard tabs.count > 1, let curId = activeTabId,
              let curIdx = tabs.firstIndex(where: { $0.id == curId }) else { return }
        captureActiveSnapshot()
        let nextIdx = (curIdx + offset + tabs.count) % tabs.count
        activeTabId = tabs[nextIdx].id
    }

    func activateTab(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if activeTabId != id {
            captureActiveSnapshot()
            activeTabId = id
            NotificationCenter.default.post(
                name: Notification.Name("PrismPluginTabActivated"),
                object: nil,
                userInfo: [
                    "id": tab.id.uuidString,
                    "title": tab.title,
                    "url": tab.urlString,
                    "profileId": tab.profileId,
                ]
            )
        }
    }

    func reapplyPluginNetRulesToAllTabs() {
        let plugins = syncEngine?.sidebarPlugins ?? []
        for tab in tabs {
            guard let webView = tab.webView else { continue }
            PluginNetRulesEngine.shared.apply(
                to: webView.configuration.userContentController,
                plugins: plugins,
                profileId: tab.profileId
            )
        }
    }

    func captureActiveSnapshot() {
        guard let tab = activeTab, !tab.isNewTab, let webView = tab.webView else { return }
        guard webView.bounds.width > 10, webView.bounds.height > 10 else { return }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        config.snapshotWidth = 360
        webView.takeSnapshot(with: config) { [weak tab] image, _ in
            guard let image, let tab else { return }
            Task { @MainActor in
                tab.snapshot = image
            }
        }
    }

    /// DevTools capture hooks exist in a page only while DevTools is open: they are evaluated into
    /// the page world on demand (and on each commit while open), never as a document-start script.
    func setDevToolsActive(_ active: Bool) {
        guard devToolsActive != active else { return }
        devToolsActive = active
        let js = active
            ? MediaSnifferScripts.devToolsHookInstallJS
            : MediaSnifferScripts.controlEventDispatchJS(payloadJSON: "{\"devTools\":false}")
        for tab in tabs {
            tab.webView?.evaluateJavaScript(js, in: nil, in: .page, completionHandler: nil)
        }
    }

    func applyAdblockToAllTabs() {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        for tab in tabs {
            guard let webView = tab.webView else { continue }
            let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            AdBlockManager.shared.apply(to: webView.configuration.userContentController, enabled: adblockEnabled && profile.fingerprint.blockTrackers)
        }
    }

    func reapplyUserscriptsToAllTabs(onlyProfileId: String? = nil) {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        for tab in tabs {
            guard let webView = tab.webView else { continue }
            if let onlyProfileId, tab.profileId != onlyProfileId { continue }
            let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            configureUserScripts(
                on: webView.configuration.userContentController,
                profile: profile,
                initialURL: webView.url ?? URL(string: tab.urlString),
                tab: tab
            )
        }
    }

    /// GM storage is baked into each script when it is registered. After GM_setValue, rebuild
    /// the profile's scripts (debounced) so the next page load sees the new values.
    private func scheduleUserscriptStorageRefresh(profileId: String) {
        pendingStorageRefreshProfiles.insert(profileId)
        userscriptStorageRefreshTask?.cancel()
        userscriptStorageRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let targets = self.pendingStorageRefreshProfiles
            self.pendingStorageRefreshProfiles.removeAll()
            for pid in targets {
                self.reapplyUserscriptsToAllTabs(onlyProfileId: pid)
            }
        }
    }

    func applyRemotePortableSettings(_ remote: PortableSettings) {
        if let lang = remote.language {
            let mapped: AppLanguageSetting = (lang == .en) ? .en : .zhCN
            if appLanguage != mapped {
                isApplyingRemoteSettings = true
                appLanguage = mapped
                isApplyingRemoteSettings = false
            }
        }
        if let theme = remote.theme, appTheme != theme {
            isApplyingRemoteSettings = true
            appTheme = theme
            isApplyingRemoteSettings = false
        }
        if let engine = remote.searchEngine, searchEngine != engine {
            isApplyingRemoteSettings = true
            searchEngine = engine
            isApplyingRemoteSettings = false
        }
        if let strip = remote.stripTrackingParams, stripTrackingParams != strip {
            isApplyingRemoteSettings = true
            stripTrackingParams = strip
            isApplyingRemoteSettings = false
        }
        if let blockJumps = remote.blockRogueAppJumps, blockRogueAppJumps != blockJumps {
            isApplyingRemoteSettings = true
            blockRogueAppJumps = blockJumps
            isApplyingRemoteSettings = false
        }
        if let enterTopHit = remote.omniboxEnterTopHitEnabled, omniboxEnterTopHitEnabled != enterTopHit {
            isApplyingRemoteSettings = true
            omniboxEnterTopHitEnabled = enterTopHit
            isApplyingRemoteSettings = false
        }
        if let autoTrans = remote.alwaysAutoTranslateEnglish, autoTranslateEnglish != autoTrans {
            isApplyingRemoteSettings = true
            autoTranslateEnglish = autoTrans
            isApplyingRemoteSettings = false
        }
    }

    func handleProfilesChanged() {
        guard let syncEngine, !syncEngine.profiles.isEmpty else { return }
        let profiles = syncEngine.profiles
        let validIds = Set(profiles.map(\.id))
        if !validIds.contains(selectedProfileId) {
            selectedProfileId = "default"
        }
        var reassignedAny = false
        for tab in tabs {
            if !validIds.contains(tab.profileId) {
                let targetUrl = URL(string: tab.urlString)
                tab.teardown()
                tab.profileId = "default"
                reassignedAny = true
                if !tab.isNewTab, let targetUrl {
                    load(url: targetUrl, in: tab)
                }
                continue
            }
            guard let webView = tab.webView else { continue }
            let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            ProfileDataStoreRegistry.shared.applyProxy(for: profile, to: webView.configuration.websiteDataStore)
            let pageURL = webView.url ?? URL(string: tab.urlString)
            if tab.isDesktopMode {
                webView.customUserAgent = NativeSafariUserAgentHelper.desktopSafariUserAgent()
            } else if ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
                      !ProfileFingerprintBypass.isBypassURL(pageURL),
                      let customUA = profile.fingerprint.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !customUA.isEmpty {
                webView.customUserAgent = customUA
            } else {
                webView.customUserAgent = nil
            }
            AdBlockManager.shared.apply(
                to: webView.configuration.userContentController,
                enabled: adblockEnabled && profile.fingerprint.blockTrackers
            )
            configureUserScripts(
                on: webView.configuration.userContentController,
                profile: profile,
                initialURL: pageURL,
                force: false
            )
        }
        if reassignedAny {
            scheduleSessionSave()
        }
        refreshActiveNetworkSession()
        objectWillChange.send()
    }

    func applyProfileChanges(profileId: String, reloadLiveTabs: Bool = true) {
        handleProfilesChanged()
        guard reloadLiveTabs else { return }
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let profile = profiles.first(where: { $0.id == profileId }) ?? .defaultProfile
        for tab in tabs where tab.profileId == profileId && !tab.isNewTab {
            guard let webView = tab.webView else { continue }
            if let currentURL = webView.url ?? URL(string: tab.urlString),
               let scheme = currentURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                webView.load(makeNavigationRequest(for: currentURL, profile: profile))
            } else {
                webView.reload()
            }
        }
    }

    func clearWebsiteData(for profile: BrowserProfile) async {
        await ProfileDataStoreRegistry.shared.clearData(for: profile)
        showToast(L10n.t("已清空 \"\(profile.name)\" 的 Cookie 与缓存", "Cleared cookies & cache for \"\(profile.name)\""))
    }

    func syncAppJumpShieldToAllTabs() {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        for tab in tabs {
            guard let webView = tab.webView else { continue }
            let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            let pageURL = webView.url ?? URL(string: tab.urlString)
            let enabled = blockRogueAppJumps && profile.fingerprint.blockTrackers && !isHostAppJumpWhitelisted(pageURL)
            configureUserScripts(on: webView.configuration.userContentController, profile: profile, initialURL: pageURL, tab: tab)
            let js = MediaSnifferScripts.controlEventDispatchJS(payloadJSON: "{\"appJumpShield\":\(enabled ? "true" : "false")}")
            webView.evaluateJavaScript(js, in: nil, in: .page, completionHandler: nil)
        }
    }

    func markActiveTabUserInteraction() {
        activeTab?.markUserInteraction()
    }

    func extractReaderArticle(completion: @escaping (ReaderArticle?) -> Void) {
        guard let tab = activeTab, !tab.isNewTab, let webView = tab.webView else {
            completion(nil)
            return
        }
        webView.evaluateJavaScript(MediaSnifferScripts.extractReaderJS, in: nil, in: .defaultClient) { result in
            guard case .success(let rawVal) = result,
                  let dict = rawVal as? [String: Any],
                  let paragraphs = dict["paragraphs"] as? [String],
                  !paragraphs.isEmpty else {
                Task { @MainActor in completion(nil) }
                return
            }
            let article = ReaderArticle(
                title: (dict["title"] as? String) ?? tab.title,
                byline: (dict["byline"] as? String) ?? "",
                siteHost: (dict["siteHost"] as? String) ?? "",
                paragraphs: paragraphs
            )
            Task { @MainActor in completion(article) }
        }
    }

    func findInActivePage(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tab = activeTab, !tab.isNewTab, let webView = tab.webView else { return }
        webView.isFindInteractionEnabled = true
        if !trimmed.isEmpty {
            webView.findInteraction?.searchText = trimmed
        }
        webView.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    func navigateActive(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let tab = activeTab else { return }

        if let url = resolveUserInputToURL(trimmed) {
            load(url: url, in: tab)
        }
    }

    private static let trackingQueryKeys: Set<String> = [
        "fbclid", "gclid", "yclid", "mc_cid", "mc_eid", "igshid",
        "spm", "vd_source", "share_source", "share_medium", "share_plat",
        "si", "_hsenc", "_hsmi",
    ]

    func cleanTrackingParamsIfEnabled(_ url: URL) -> URL {
        guard stripTrackingParams,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems, !items.isEmpty else {
            return url
        }
        let filtered = items.filter { item in
            let lower = item.name.lowercased()
            if lower.hasPrefix("utm_") { return false }
            return !Self.trackingQueryKeys.contains(lower)
        }
        if filtered.count == items.count {
            return url
        }
        comps.queryItems = filtered.isEmpty ? nil : filtered
        return comps.url ?? url
    }

    func makeNavigationRequest(for url: URL, profile: BrowserProfile) -> URLRequest {
        let cleaned = cleanTrackingParamsIfEnabled(url)
        var req = URLRequest(url: cleaned, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30)
        req.allowsExpensiveNetworkAccess = true
        req.allowsConstrainedNetworkAccess = true
        req.networkServiceType = .responsiveData
        if ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
           !ProfileFingerprintBypass.isBypassURL(cleaned),
           let lang = ProfileDataStoreRegistry.shared.effectiveLanguage(for: profile) {
            let header = ProfilePresets.formatAcceptLanguage(lang)
            if !header.isEmpty {
                req.setValue(header, forHTTPHeaderField: "Accept-Language")
            }
        }
        return req
    }

    func load(url: URL, in tab: BrowserTab, seekSeconds: Double? = nil) {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
        ensureAutoGeoAlignedIfNeeded(for: profile, force: false)
        let req = makeNavigationRequest(for: url, profile: profile)
        let effectiveURL = req.url ?? url
        let webView = ensureWebView(for: tab)
        tab.pendingInteractionState = nil
        tab.isNewTab = false
        tab.urlString = effectiveURL.absoluteString
        tab.isTranslated = false
        tab.lastTranslatedTargetLang = nil
        tab.loadError = nil
        tab.topBackdropColor = nil
        tab.matchedPasswords = []
        tab.showAutofillBar = false
        tab.blockedAppJumpURL = nil
        tab.pendingSeekSeconds = (seekSeconds ?? 0) > 0 ? seekSeconds : nil
        applyWebDarkAppearance(to: webView, url: effectiveURL)
        webView.load(req)
    }

    /// `popupConfiguration` is the configuration WebKit hands to `createWebViewWith`; the popup must be
    /// built from it (that is what keeps `window.opener` and the opener's data store). It gets its
    /// own user content controller so the opener and the popup never share (or tear down) handlers.
    func ensureWebView(for tab: BrowserTab, popupConfiguration: WKWebViewConfiguration? = nil) -> WKWebView {
        if let existing = tab.webView {
            return existing
        }
        let profile = (syncEngine?.profiles ?? [.defaultProfile]).first(where: { $0.id == tab.profileId }) ?? .defaultProfile
        let config: WKWebViewConfiguration
        if let popupConfiguration {
            config = popupConfiguration
            config.userContentController = WKUserContentController()
        } else {
            config = WKWebViewConfiguration()
            config.websiteDataStore = ProfileDataStoreRegistry.shared.dataStore(for: profile, isPrivate: tab.isPrivate)
        }
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.applicationNameForUserAgent = NativeSafariUserAgentHelper.mobileSafariApplicationName()
        if config.urlSchemeHandler(forURLScheme: "prism-ext") == nil {
            config.setURLSchemeHandler(PluginVirtualProtocolHandler.shared, forURLScheme: "prism-ext")
        }

        let ucc = config.userContentController
        let bridgeHandler = WeakScriptMessageHandler(self)
        ucc.add(bridgeHandler, contentWorld: .defaultClient, name: "prismBridge")
        ucc.add(bridgeHandler, contentWorld: .defaultClient, name: "prismTopColor")
        ucc.add(bridgeHandler, contentWorld: .defaultClient, name: "prismGmBridge")
        configureUserScripts(on: ucc, profile: profile, initialURL: URL(string: tab.urlString), tab: tab)
        AdBlockManager.shared.apply(to: ucc, enabled: adblockEnabled && profile.fingerprint.blockTrackers)
        PluginNetRulesEngine.shared.apply(to: ucc, plugins: syncEngine?.sidebarPlugins ?? [], profileId: profile.id)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        webView.isFindInteractionEnabled = true
        if tab.isDesktopMode {
            webView.customUserAgent = NativeSafariUserAgentHelper.desktopSafariUserAgent()
        } else if ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
                  !ProfileFingerprintBypass.isBypassURL(URL(string: tab.urlString)),
                  let customUA = profile.fingerprint.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !customUA.isEmpty {
            webView.customUserAgent = customUA
        }
        tab.webView = webView
        tab.webViewRevision += 1

        tab.progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                let p = webView.estimatedProgress
                if abs(tab.estimatedProgress - p) > 0.015 || p >= 1.0 || p <= 0.01 {
                    tab.estimatedProgress = p
                }
            }
        }
        tab.loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                if tab.isLoading != webView.isLoading {
                    tab.isLoading = webView.isLoading
                }
            }
        }
        tab.titleObservation = webView.observe(\.title, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                if let nextTitle = webView.title, !nextTitle.isEmpty, tab.title != nextTitle {
                    tab.title = nextTitle
                }
            }
        }
        tab.urlObservation = webView.observe(\.url, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                if let nextUrl = webView.url?.absoluteString, !nextUrl.isEmpty, tab.urlString != nextUrl {
                    tab.urlString = nextUrl
                }
            }
        }
        tab.backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                if tab.canGoBack != webView.canGoBack {
                    tab.canGoBack = webView.canGoBack
                }
            }
        }
        tab.forwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak tab, weak webView] _, _ in
            Task { @MainActor [weak tab, weak webView] in
                guard let tab, let webView else { return }
                if tab.canGoForward != webView.canGoForward {
                    tab.canGoForward = webView.canGoForward
                }
            }
        }
        tab.themeColorObservation = webView.observe(\.themeColor, options: [.new]) { [weak self, weak tab, weak webView] _, _ in
            Task { @MainActor [weak self, weak tab, weak webView] in
                guard let self, let tab, let webView else { return }
                if let themeColor = webView.themeColor {
                    self.applySampledTopColor(themeColor, to: webView, for: tab)
                } else {
                    webView.evaluateJavaScript("window.__prismSampleTopColor && window.__prismSampleTopColor(true);", in: nil, in: .defaultClient, completionHandler: nil)
                }
            }
        }
        applyWebDarkAppearance(to: webView, url: URL(string: tab.urlString))
        return webView
    }

    private func configureUserScripts(on ucc: WKUserContentController, profile: BrowserProfile, initialURL: URL?, tab: BrowserTab? = nil, force: Bool = true) {
        let shieldEnabled = blockRogueAppJumps && profile.fingerprint.blockTrackers && !isHostAppJumpWhitelisted(initialURL)
        let fpScript = ProfileDataStoreRegistry.shared.fingerprintUserScript(for: profile)
        let personaSig = ProfileDataStoreRegistry.shared.personaSignature(for: profile)
        let darkSig = "\(appTheme.rawValue)|\(webDarkModeFollowTheme ? 1 : 0)|\(webDarkModeWhitelistHosts.sorted().joined(separator: ","))"
        let allUserscripts = syncEngine?.userscripts ?? []
        let allPlugins = syncEngine?.sidebarPlugins ?? []
        let scriptSig = [
            shieldEnabled ? "1" : "0",
            personaSig,
            profile.id,
            darkSig,
            String(allUserscripts.count),
            String(allPlugins.count),
        ].joined(separator: "#")

        let ownerTab = tab ?? tabs.first(where: { $0.webView?.configuration.userContentController === ucc })
        if !force, let ownerTab, ownerTab.lastScriptSignature == scriptSig {
            return
        }
        if let ownerTab {
            ownerTab.lastScriptSignature = scriptSig
        }

        // Never register a message handler in the page world: it would expose `window.webkit`.
        // Page-world userscripts reach native through the isolated bridge's event relay.
        ucc.removeAllScriptMessageHandlers(from: .page)

        ucc.removeAllUserScripts()
        ucc.addUserScript(shieldEnabled ? Self.cachedShieldOnScript : Self.cachedShieldOffScript)
        ucc.addUserScript(Self.cachedIsolatedBridgeScript)
        ucc.addUserScript(Self.cachedImeHealerScript)
        if let fpScript {
            ucc.addUserScript(fpScript)
        }
        let startScriptObj: WKUserScript
        if let cachedDark = cachedDarkStartScript, cachedDark.sig == darkSig {
            startScriptObj = cachedDark.script
        } else {
            let startScript = WebDarkModeScripts.documentStartSource(
                themeMode: appTheme.rawValue,
                followThemeDark: webDarkModeFollowTheme,
                whitelistHosts: webDarkModeWhitelistHosts
            )
            startScriptObj = WKUserScript(source: startScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
            cachedDarkStartScript = (sig: darkSig, script: startScriptObj)
        }
        ucc.addUserScript(startScriptObj)
        ucc.addUserScript(Self.cachedDarkEndScript)
        if !allUserscripts.isEmpty {
            let userscripts = UserscriptRuntime.shared.buildWKUserScripts(
                scripts: allUserscripts,
                profileId: profile.id
            )
            for us in userscripts {
                ucc.addUserScript(us)
            }
        }
        if !allPlugins.isEmpty {
            var registeredWorlds = Set<String>()
            for plugin in allPlugins where plugin.enabled {
                if plugin.disabledProfileIds?.contains(profile.id) == true { continue }
                guard registeredWorlds.insert(plugin.id).inserted else { continue }
                let world = PluginPageRuntimeSource.contentScriptWorld(for: plugin.id)
                ucc.removeScriptMessageHandler(forName: "prismPluginPageBridge", contentWorld: world)
                ucc.addScriptMessageHandler(WeakPluginBridgeReplyHandler(self), contentWorld: world, name: "prismPluginPageBridge")
            }
            let pluginScripts = PluginContentScriptEngine.shared.buildWKUserScripts(
                plugins: allPlugins,
                profileId: profile.id,
                isPrivate: ownerTab?.isPrivate ?? false
            )
            for ps in pluginScripts {
                ucc.addUserScript(ps)
            }
        }
    }

    func fallbackBackdropColor(for url: URL?, trait: UITraitCollection? = nil) -> UIColor {
        let isWhitelisted: Bool = {
            guard let host = normalizedHTTPHost(from: url) else { return false }
            return webDarkModeWhitelistHosts.contains(host)
        }()
        if !webDarkModeFollowTheme || isWhitelisted || appTheme == .light {
            return Self.standardLightBackdropColor
        }
        if appTheme == .dark {
            return Self.standardDarkBackdropColor
        }
        if let trait {
            return trait.userInterfaceStyle == .dark ? Self.standardDarkBackdropColor : Self.standardLightBackdropColor
        }
        return Self.dynamicSystemBackdropColor
    }

    func applyWebDarkAppearance(to webView: WKWebView, url: URL? = nil, trait: UITraitCollection? = nil) {
        let targetURL = url ?? webView.url
        let isWhitelisted: Bool = {
            guard let host = normalizedHTTPHost(from: targetURL) else { return false }
            return webDarkModeWhitelistHosts.contains(host)
        }()

        let targetStyle: UIUserInterfaceStyle
        if !webDarkModeFollowTheme || isWhitelisted {
            targetStyle = .light
        } else {
            switch appTheme {
            case .dark:
                targetStyle = .dark
            case .light:
                targetStyle = .light
            case .system:
                targetStyle = .unspecified
            }
        }

        if webView.overrideUserInterfaceStyle != targetStyle {
            webView.overrideUserInterfaceStyle = targetStyle
        }
        if webView.isOpaque {
            webView.isOpaque = false
        }

        let tab = tabs.first(where: { $0.webView === webView })
        let effectiveTrait = trait ?? webView.superview?.traitCollection ?? UITraitCollection.current
        let resolvedColor = tab?.topBackdropColor ?? fallbackBackdropColor(for: targetURL, trait: effectiveTrait)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        webView.backgroundColor = resolvedColor
        webView.scrollView.backgroundColor = resolvedColor
        if #available(iOS 15.0, *) {
            webView.underPageBackgroundColor = resolvedColor
        }
        if let host = webView.superview as? PrismTopColorHost {
            host.applyTopColor(resolvedColor, from: effectiveTrait)
        }
        CATransaction.commit()

        if tab?.id == activeTabId, let activeTab = tab, !activeTab.isNewTab {
            StatusBarStyleManager.shared.applyStyle(for: resolvedColor, fallbackTrait: effectiveTrait)
        }
    }

    func applySampledTopColor(_ color: UIColor, to webView: WKWebView, for tab: BrowserTab? = nil) {
        let targetTab = tab ?? tabs.first(where: { $0.webView === webView })
        targetTab?.topBackdropColor = color
        let effectiveTrait = webView.superview?.traitCollection ?? UITraitCollection.current
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
        if #available(iOS 15.0, *) {
            webView.underPageBackgroundColor = color
        }
        if let host = webView.superview as? PrismTopColorHost {
            host.applyTopColor(color, from: effectiveTrait)
        }
        CATransaction.commit()
        if targetTab?.id == activeTabId {
            StatusBarStyleManager.shared.applyStyle(for: color, fallbackTrait: effectiveTrait)
        }
    }

    func handleNativeTraitAppearanceChange(
        isDarkNow: Bool,
        webView: WKWebView?,
        trait: UITraitCollection
    ) {
        guard UIApplication.shared.applicationState != .background else { return }
        if let ws = webView?.window?.windowScene, ws.activationState == .background {
            return
        }
        systemIsDark = isDarkNow
        guard let webView else { return }
        if let tab = tabs.first(where: { $0.webView === webView }) {
            tab.topBackdropColor = nil
        }
        let baselineColor = fallbackBackdropColor(for: webView.url, trait: trait)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        webView.backgroundColor = baselineColor
        webView.scrollView.backgroundColor = baselineColor
        if #available(iOS 15.0, *) {
            webView.underPageBackgroundColor = baselineColor
        }
        if let host = webView.superview as? PrismTopColorHost {
            host.applyTopColor(baselineColor, from: trait)
        }
        CATransaction.commit()
        StatusBarStyleManager.shared.applyStyle(for: baselineColor, fallbackTrait: trait)
        webView.evaluateJavaScript(
            "window.__prismOnTraitChanged && window.__prismOnTraitChanged();",
            in: nil,
            in: .defaultClient,
            completionHandler: nil
        )
    }

    func syncAppearanceOnForegroundResume(window: UIWindow?) {
        let effectiveTrait = window?.traitCollection ?? UITraitCollection.current
        let actualDark = effectiveTrait.userInterfaceStyle == .dark
        let changed = (systemIsDark != actualDark)
        systemIsDark = actualDark

        let whitelistJSON: String = {
            guard let data = try? JSONEncoder().encode(Array(webDarkModeWhitelistHosts).sorted()),
                  let str = String(data: data, encoding: .utf8) else {
                return "[]"
            }
            return str
        }()
        let followStr = webDarkModeFollowTheme ? "true" : "false"

        for tab in tabs {
            if changed {
                tab.topBackdropColor = nil
            }
            guard let webView = tab.webView else { continue }
            let targetURL = webView.url ?? URL(string: tab.urlString)
            applyWebDarkAppearance(to: webView, url: targetURL, trait: effectiveTrait)
            let enabled = effectiveWebDarkEnabled(for: targetURL)
            webView.evaluateJavaScript(
                "window.__prismSyncConfig && window.__prismSyncConfig(\"\(appTheme.rawValue)\", \(followStr), \(whitelistJSON)); window.__prismSetWebDark && window.__prismSetWebDark(\(enabled ? "true" : "false")); window.__prismOnTraitChanged && window.__prismOnTraitChanged();",
                in: nil,
                in: .defaultClient,
                completionHandler: nil
            )
        }
    }

    func applyWebDarkModeToAllTabs() {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let whitelistJSON: String = {
            guard let data = try? JSONEncoder().encode(Array(webDarkModeWhitelistHosts).sorted()),
                  let str = String(data: data, encoding: .utf8) else {
                return "[]"
            }
            return str
        }()
        for tab in tabs {
            tab.topBackdropColor = nil
            guard let webView = tab.webView else { continue }
            let targetURL = webView.url ?? URL(string: tab.urlString)
            applyWebDarkAppearance(to: webView, url: targetURL)
            let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            configureUserScripts(on: webView.configuration.userContentController, profile: profile, initialURL: targetURL, tab: tab)
            let enabled = effectiveWebDarkEnabled(for: targetURL)
            let followStr = webDarkModeFollowTheme ? "true" : "false"
            webView.evaluateJavaScript(
                "window.__prismSyncConfig && window.__prismSyncConfig(\"\(appTheme.rawValue)\", \(followStr), \(whitelistJSON)); window.__prismSetWebDark && window.__prismSetWebDark(\(enabled ? "true" : "false"));",
                in: nil,
                in: .defaultClient,
                completionHandler: nil
            )
        }
    }

    func switchProfileForActiveTab(_ profileId: String) {
        guard let tab = activeTab else { return }
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        guard let targetProfile = profiles.first(where: { $0.id == profileId }) else { return }
        selectedProfileId = profileId
        for blankTab in tabs where blankTab.id != tab.id && blankTab.isNewTab {
            blankTab.profileId = profileId
        }
        if tab.profileId != profileId {
            let currentUrl = URL(string: tab.urlString)
            let wasNewTab = tab.isNewTab
            tab.teardown()
            tab.profileId = profileId
            tab.loadError = nil
            objectWillChange.send()
            saveSessionImmediately()
            if !wasNewTab, let currentUrl {
                load(url: currentUrl, in: tab)
            }
        } else {
            objectWillChange.send()
            saveSessionImmediately()
        }
        refreshActiveNetworkSession()
        ensureAutoGeoAlignedIfNeeded(for: targetProfile, force: false)
        showToast(L10n.t("已切换至「\(targetProfile.name)」", "Switched to \"\(targetProfile.name)\""))
    }

    func refreshAutoGeoForActiveProfileIfNeeded(force: Bool = false) {
        ensureAutoGeoAlignedIfNeeded(for: activeProfile, force: force)
    }

    func ensureAutoGeoAlignedIfNeeded(for profile: BrowserProfile, force: Bool = false) {
        guard ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
              profile.fingerprint.autoAlignProxyGeo != false else {
            return
        }
        let manualTzEmpty = (profile.fingerprint.timezone ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let manualLangEmpty = (profile.fingerprint.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard manualTzEmpty || manualLangEmpty else {
            return
        }

        let currentSig = ProfileDataStoreRegistry.shared.proxySignature(for: profile)
        let now = Date().timeIntervalSince1970
        let geo = profile.fingerprint.resolvedGeo
        let isAligned = geo?.status == "aligned"
        let sigMatches = geo?.proxySig == currentSig
        let ageSec = (now * 1000 - (geo?.updatedAt ?? 0)) / 1000
        let needsProbe = force || !isAligned || !sigMatches || ageSec > 300
        guard needsProbe else { return }

        if inFlightGeoProbeIds.contains(profile.id) { return }
        if !force, let lastAttempt = lastGeoProbeAttemptByProfile[profile.id], now - lastAttempt < 10 {
            return
        }

        inFlightGeoProbeIds.insert(profile.id)
        lastGeoProbeAttemptByProfile[profile.id] = now

        let prevEffTz = ProfileDataStoreRegistry.shared.effectiveTimezone(for: profile)
        let prevEffLang = ProfileDataStoreRegistry.shared.effectiveLanguage(for: profile)
        let targetProfileId = profile.id

        Task { [weak self] in
            let result = await ProfileDataStoreRegistry.shared.probeExitGeo(for: profile)
            await MainActor.run {
                guard let self else { return }
                self.inFlightGeoProbeIds.remove(targetProfileId)
                guard result.status == "aligned" else { return }
                let profiles = self.syncEngine?.profiles ?? [.defaultProfile]
                guard var latest = profiles.first(where: { $0.id == targetProfileId }) else { return }
                // Ensure proxy config hasn't changed while probing
                guard ProfileDataStoreRegistry.shared.proxySignature(for: latest) == result.proxySig else { return }
                latest.fingerprint.resolvedGeo = result
                self.syncEngine?.upsertProfile(latest)

                let nextEffTz = ProfileDataStoreRegistry.shared.effectiveTimezone(for: latest)
                let nextEffLang = ProfileDataStoreRegistry.shared.effectiveLanguage(for: latest)
                if prevEffTz != nextEffTz || prevEffLang != nextEffLang {
                    self.applyProfileChanges(profileId: targetProfileId, reloadLiveTabs: true)
                    if let nextEffTz, !nextEffTz.isEmpty, self.activeProfile.id == targetProfileId {
                        self.showToast(L10n.t("时区已自动对齐：\(nextEffTz)", "Timezone aligned: \(nextEffTz)"))
                    }
                } else {
                    self.handleProfilesChanged()
                }
            }
        }
    }

    func toggleDesktopUserAgent() {
        guard let tab = activeTab else { return }
        tab.isDesktopMode.toggle()
        objectWillChange.send()
        guard let webView = tab.webView else { return }
        if tab.isDesktopMode {
            webView.customUserAgent = NativeSafariUserAgentHelper.desktopSafariUserAgent()
        } else {
            let profile = (syncEngine?.profiles ?? [.defaultProfile]).first(where: { $0.id == tab.profileId }) ?? .defaultProfile
            let pageURL = webView.url ?? URL(string: tab.urlString)
            if ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
               !ProfileFingerprintBypass.isBypassURL(pageURL),
               let ua = profile.fingerprint.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ua.isEmpty {
                webView.customUserAgent = ua
            } else {
                webView.customUserAgent = nil
            }
        }
        webView.reload()
    }

    func togglePageTranslation(isAuto: Bool = false) {
        guard let tab = activeTab, let webView = tab.webView else { return }
        let targetLang = translationTargetLang
        let currentHost = normalizedHTTPHost(from: webView.url ?? URL(string: tab.urlString))

        if tab.isTranslated && !isAuto {
            webView.evaluateJavaScript(TranslatorService.toggleOriginalJS(), in: nil, in: .defaultClient) { [weak self, weak tab] _ in
                Task { @MainActor in
                    tab?.isTranslated = false
                    if let currentHost {
                        self?.autoTranslateDismissedHosts.insert(currentHost)
                    }
                }
            }
            return
        }

        if let prevLang = tab.lastTranslatedTargetLang, prevLang != targetLang {
            webView.evaluateJavaScript(TranslatorService.resetTranslationCacheJS, in: nil, in: .defaultClient) { [weak self] _ in
                Task { @MainActor in
                    tab.lastTranslatedTargetLang = nil
                    tab.isTranslated = false
                    self?.performPageTranslation(in: tab, webView: webView, targetLang: targetLang, isAuto: isAuto)
                }
            }
            return
        }

        performPageTranslation(in: tab, webView: webView, targetLang: targetLang, isAuto: isAuto)
    }

    private func performPageTranslation(in tab: BrowserTab, webView: WKWebView, targetLang: String, isAuto: Bool) {
        if !isAuto {
            showToast(L10n.t("正在翻译网页...", "Translating page..."))
        }
        webView.evaluateJavaScript(TranslatorService.collectNodesJS, in: nil, in: .defaultClient) { [weak self, weak tab, weak webView] result in
            guard let self, let tab, let webView else { return }
            guard case .success(let rawRes) = result, let dict = rawRes as? [String: Any] else {
                if !isAuto {
                    Task { @MainActor in
                        self.showToast(L10n.t("未检测到可翻译正文", "No translatable text found"))
                    }
                }
                return
            }
            if (dict["toggleOn"] as? Bool) == true {
                Task { @MainActor in
                    tab.isTranslated = true
                    tab.lastTranslatedTargetLang = targetLang
                }
                return
            }
            guard let texts = dict["texts"] as? [String], !texts.isEmpty else {
                if !isAuto {
                    Task { @MainActor in
                        self.showToast(L10n.t("未检测到可翻译正文", "No translatable text found"))
                    }
                }
                return
            }
            Task {
                let (translated, ok) = await TranslatorService.translateBatch(texts, targetLang: targetLang)
                guard ok else {
                    if !isAuto {
                        await MainActor.run {
                            tab.isTranslated = false
                            self.showToast(L10n.t("翻译请求失败，请检查网络后重试", "Translation failed, please try again"))
                        }
                    }
                    return
                }
                let applyJS = TranslatorService.applyTranslationsJS(translated)
                await MainActor.run {
                    webView.evaluateJavaScript(applyJS, in: nil, in: .defaultClient) { res in
                        Task { @MainActor in
                            if case .success = res {
                                tab.isTranslated = true
                                tab.lastTranslatedTargetLang = targetLang
                                if isAuto {
                                    self.showToast(L10n.t("已自动翻译为 \(targetLang)", "Auto-translated to \(targetLang)"))
                                }
                            } else if !isAuto {
                                tab.isTranslated = false
                                self.showToast(L10n.t("应用译文失败", "Failed to apply translations"))
                            }
                        }
                    }
                }
            }
        }
    }

    func toggleBookmarkCurrentPage() {
        guard let tab = activeTab, !tab.isNewTab, !tab.urlString.isEmpty, let syncEngine else { return }
        if let idx = syncEngine.bookmarks.firstIndex(where: { $0.url == tab.urlString }) {
            let existing = syncEngine.bookmarks[idx]
            syncEngine.recordDeletedBookmark(existing)
            showToast(L10n.t("已移除书签", "Bookmark removed"))
        } else {
            let item = BookmarkItem(
                id: UUID().uuidString,
                type: "url",
                parentId: nil,
                order: syncEngine.bookmarks.count,
                title: tab.title.isEmpty ? tab.urlString : tab.title,
                url: tab.urlString,
                favicon: nil,
                profileId: tab.profileId,
                createdAt: Date().timeIntervalSince1970 * 1000,
                updatedAt: Date().timeIntervalSince1970 * 1000
            )
            syncEngine.markBookmarkChanged(item)
            showToast(L10n.t("已收藏并同步到云端", "Bookmarked & syncing"))
        }
        syncEngine.notifyScopeDirty("bookmarks")
    }

    func isCurrentBookmarked() -> Bool {
        guard let tab = activeTab, !tab.urlString.isEmpty, let syncEngine else { return false }
        return syncEngine.bookmarks.contains(where: { $0.url == tab.urlString })
    }

    func allowOnceAppJump(_ url: URL) {
        allowedOnceJumpURL = url
        allowedOnceJumpExpiresAt = Date().timeIntervalSince1970 + 3.0
        blockedAppBannerDismissTask?.cancel()
        blockedAppBannerDismissTask = nil
        activeTab?.blockedAppJumpURL = nil
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func showBlockedAppJumpBanner(_ url: URL, on tab: BrowserTab?) {
        guard let tab else { return }
        tab.blockedAppJumpURL = url
        blockedAppBannerDismissTask?.cancel()
        blockedAppBannerDismissTask = Task { @MainActor [weak tab] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let tab else { return }
            if tab.blockedAppJumpURL == url {
                tab.blockedAppJumpURL = nil
            }
        }
    }

    private func confirmSystemCommunicationURL(_ url: URL) {
        let scheme = (url.scheme ?? "").lowercased()
        let title = L10n.t("打开外部通信应用", "Open System App")
        let targetText = url.absoluteString
        let actionLabel: String = {
            switch scheme {
            case "tel", "facetime", "facetime-audio":
                return L10n.t("呼叫", "Call")
            case "sms":
                return L10n.t("发送短信", "Message")
            case "mailto":
                return L10n.t("发送邮件", "Mail")
            default:
                return L10n.t("打开", "Open")
            }
        }()

        let alert = UIAlertController(title: title, message: targetText, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.t("取消", "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: actionLabel, style: .default) { _ in
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        })
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController {
            var presenter = root
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            presenter.present(alert, animated: true)
        }
    }

    private func evaluateAppJumpShieldPolicy(
        for url: URL,
        in webView: WKWebView,
        isMainFrame: Bool,
        isNewWindow: Bool
    ) -> WKNavigationActionPolicy {
        let now = Date().timeIntervalSince1970
        let isAllowedOnce: Bool
        if let allowed = allowedOnceJumpURL, allowed == url, now <= allowedOnceJumpExpiresAt {
            isAllowedOnce = true
            allowedOnceJumpURL = nil
            allowedOnceJumpExpiresAt = 0
        } else {
            if allowedOnceJumpURL != nil && now > allowedOnceJumpExpiresAt {
                allowedOnceJumpURL = nil
                allowedOnceJumpExpiresAt = 0
            }
            isAllowedOnce = false
        }

        let tab = tabs.first(where: { $0.webView === webView })
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let profile = profiles.first(where: { $0.id == tab?.profileId }) ?? .defaultProfile
        let currentURL = webView.url ?? tab.flatMap { URL(string: $0.urlString) }
        let shieldEnabled = blockRogueAppJumps && profile.fingerprint.blockTrackers && !isHostAppJumpWhitelisted(currentURL)
        let withinGesture = tab?.isWithinUserGestureWindow ?? false

        let decision = AppJumpShield.evaluateNavigation(
            url: url,
            currentTabURL: currentURL,
            isMainFrame: isMainFrame,
            withinGestureWindow: withinGesture,
            shieldEnabled: shieldEnabled,
            isAllowedOnce: isAllowedOnce
        )

        switch decision {
        case .allowNormal:
            let scheme = (url.scheme ?? "").lowercased()
            if shieldEnabled && (scheme == "http" || scheme == "https") {
                return Self.allowWithoutAppLink
            }
            return .allow
        case .cancelSilently(let incrementBlocked):
            if incrementBlocked {
                tab?.blockedCount += 1
            }
            return .cancel
        case .redirectInWebView(let cleanURL):
            tab?.blockedCount += 1
            if isNewWindow {
                createTab(url: cleanURL, profileId: tab?.profileId, activate: true)
            } else {
                webView.load(URLRequest(url: cleanURL))
            }
            return .cancel
        case .promptExternalApp(let externalURL, _):
            tab?.blockedCount += 1
            showBlockedAppJumpBanner(externalURL, on: tab)
            return .cancel
        case .promptSystemCommunication(let sysURL):
            confirmSystemCommunicationURL(sysURL)
            return .cancel
        }
    }

    /// Whether a saved credential belongs to the page host (same host, or one is a subdomain of the other).
    nonisolated static func credentialHostMatches(storedOrigin: String, pageHost: String) -> Bool {
        let page = pageHost.lowercased()
        let stored = (URL(string: storedOrigin)?.host ?? storedOrigin).lowercased()
        guard !page.isEmpty, !stored.isEmpty else { return false }
        return stored == page || page.hasSuffix(".\(stored)") || stored.hasSuffix(".\(page)")
    }

    func autofillWithFaceID(entry: PasswordEntry) {
        guard let tab = activeTab, let webView = tab.webView,
              let pageHost = normalizedHTTPHost(from: webView.url),
              Self.credentialHostMatches(storedOrigin: entry.origin, pageHost: pageHost) else {
            // The page moved to another site after the bar appeared; never fill there.
            activeTab?.showAutofillBar = false
            activeTab?.matchedPasswords = []
            return
        }
        let tabId = tab.id
        let context = LAContext()
        var err: NSError?
        let reason = L10n.t("验证面容 ID 以自动填充账号密码", "Authenticate to autofill credentials")
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            showToast(L10n.t("请先在系统设置中开启锁屏密码后再使用自动填充", "Set a device passcode to use autofill"))
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] ok, _ in
            guard ok else { return }
            Task { @MainActor in
                guard let self,
                      self.activeTabId == tabId,
                      let tab = self.tabs.first(where: { $0.id == tabId }),
                      let webView = tab.webView,
                      let hostNow = self.normalizedHTTPHost(from: webView.url),
                      Self.credentialHostMatches(storedOrigin: entry.origin, pageHost: hostNow) else {
                    return
                }
                webView.evaluateJavaScript(MediaSnifferScripts.autofillJS(username: entry.username, password: entry.password), in: nil, in: .defaultClient, completionHandler: nil)
                tab.showAutofillBar = false
            }
        }
    }

    func savePendingPassword(usernameOverride: String? = nil) {
        guard let tab = activeTab, let pending = tab.pendingPasswordSave, let syncEngine else { return }
        let finalUser = (usernameOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (usernameOverride ?? pending.username)
            : pending.username
        let now = Date().timeIntervalSince1970 * 1000
        let entry: PasswordEntry
        if let idx = syncEngine.passwords.firstIndex(where: { $0.origin == pending.origin && $0.username == finalUser }) {
            var updated = syncEngine.passwords[idx]
            updated.password = pending.password
            updated.updatedAt = now
            entry = updated
        } else {
            entry = PasswordEntry(
                id: UUID().uuidString,
                origin: pending.origin,
                username: finalUser,
                password: pending.password,
                note: nil,
                createdAt: now,
                updatedAt: now
            )
        }
        syncEngine.markPasswordChanged(entry)
        tab.pendingPasswordSave = nil
        showToast(L10n.t("已加密保存并同步密码", "Password saved & encrypted"))
    }

    func pushSmartClipboardToDesktop() {
        guard let syncEngine, syncEngine.loggedIn, let handoffService else {
            showToast(L10n.t("请先登录 Prism Account 后再发送", "Sign in to Prism Account first"))
            return
        }
        let board = UIPasteboard.general
        if board.hasImages, let img = board.image {
            showToast(L10n.t("正在压缩并加密发送图片...", "Compressing & sending image..."))
            Task {
                let ok = await handoffService.pushImage(image: img, title: L10n.t("剪贴板图片", "Clipboard Image"), syncEngine: syncEngine)
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    showToast(L10n.t("✅ 已加密发送剪贴板图片至电脑", "✅ Clipboard image sent to desktop"))
                } else {
                    showToast(L10n.t("图片发送失败，请重试", "Failed to send image"))
                }
            }
            return
        }
        if let text = board.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            Task {
                let ok = await handoffService.push(kind: "clipboard", title: L10n.t("剪贴板文本", "Clipboard"), url: nil, text: text, syncEngine: syncEngine)
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    showToast(L10n.t("✅ 已发送剪贴板至电脑端", "✅ Clipboard sent to desktop"))
                } else {
                    showToast(L10n.t("发送失败", "Failed"))
                }
            }
            return
        }
        showToast(L10n.t("剪贴板为空，请先复制图片或文本", "Clipboard is empty"))
    }

    func refreshClipboardWebURLPatternSilently() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { [weak self] result in
            let isWebURL = (try? result.get().contains(.probableWebURL)) ?? false
            Task { @MainActor [weak self] in
                if self?.hasClipboardWebURL != isWebURL { self?.hasClipboardWebURL = isWebURL }
            }
        }
    }

    func checkClipboardForURL() {
        let board = UIPasteboard.general
        guard board.changeCount != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = board.changeCount
        // Use privacy-safe detectPatterns first so copying ordinary text NEVER triggers iOS system paste banners
        board.detectPatterns(for: [.probableWebURL]) { [weak self] result in
            let isWebURL = (try? result.get().contains(.probableWebURL)) ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.hasClipboardWebURL != isWebURL { self.hasClipboardWebURL = isWebURL }
                guard isWebURL else { return }
                guard let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty,
                      text != self.lastPromptedClipboard,
                      text != self.activeTab?.urlString,
                      let url = self.extractHTTPURL(from: text) else { return }
                self.lastPromptedClipboard = text
                self.activeToast = ToastNotice(
                    message: L10n.t("检测到剪贴板链接：", "Clipboard URL detected: ") + (url.host ?? url.absoluteString),
                    actionTitle: L10n.t("立即打开", "Open"),
                    urlToOpen: url.absoluteString,
                    handoff: nil
                )
                let toastId = self.activeToast?.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    if self?.activeToast?.id == toastId {
                        self?.activeToast = nil
                    }
                }
            }
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "prism" else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if url.host == "open",
           let rawTarget = comps?.queryItems?.first(where: { $0.name == "url" })?.value,
           let targetUrl = URL(string: rawTarget),
           let targetScheme = targetUrl.scheme?.lowercased(),
           targetScheme == "http" || targetScheme == "https" {
            // Any app or page can fire this link: never let it open javascript:/file:/data: URLs.
            createTab(url: targetUrl, activate: true)
            return
        }
        if url.host == "share" {
            handleShareExtensionPayload(comps?.queryItems?.first(where: { $0.name == "d" })?.value)
            return
        }
        if url.host == "plugin" {
            let targetPlugin = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if targetPlugin == "share" {
                let items = PluginShareQueueStore.drain()
                NotificationCenter.default.post(
                    name: Notification.Name("PrismPluginShareReceived"),
                    object: nil,
                    userInfo: ["items": items]
                )
            } else if !targetPlugin.isEmpty {
                NotificationCenter.default.post(
                    name: Notification.Name("PrismPluginOpenSurface"),
                    object: nil,
                    userInfo: ["pluginId": targetPlugin]
                )
            }
        }
    }

    /// Payload from the share extension, carried in the URL (base64url JSON) because sideloaded
    /// builds have no App Group. Opens the shared page (or searches shared text) and also hands
    /// the items to plugins that listen for shares.
    private func handleShareExtensionPayload(_ encoded: String?) {
        guard var b64 = encoded, !b64.isEmpty, b64.count < 200_000 else { return }
        b64 = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let items = try? JSONDecoder().decode([SharedPluginItem].self, from: data),
              !items.isEmpty else { return }
        let trimmed = Array(items.prefix(8))
        NotificationCenter.default.post(
            name: Notification.Name("PrismPluginShareReceived"),
            object: nil,
            userInfo: ["items": trimmed]
        )
        var target: URL?
        for item in trimmed {
            if let raw = item.url, let u = URL(string: raw), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" {
                target = u
                break
            }
            if let text = item.text, let u = extractHTTPURL(from: text) {
                target = u
                break
            }
        }
        if target == nil,
           let text = trimmed.compactMap({ $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
            target = searchEngine.searchURL(for: String(text.prefix(512)))
        }
        if let target {
            createTab(url: target, activate: true)
        }
    }

    func showToast(_ message: String, actionTitle: String? = nil, urlToOpen: String? = nil, handoff: HandoffPayload? = nil) {
        let notice = ToastNotice(message: message, actionTitle: actionTitle, urlToOpen: urlToOpen, handoff: handoff)
        activeToast = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            if self?.activeToast?.id == notice.id {
                self?.activeToast = nil
            }
        }
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    private func topMostPresenter() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else {
            return nil
        }
        var current = root
        while let presented = current.presentedViewController {
            current = presented
        }
        return current
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let tab = tabs.first(where: { $0.webView === webView })
        preferences.preferredContentMode = (tab?.isDesktopMode == true) ? .desktop : .mobile
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        // <a download> (including blob: / data: links) → WKDownload instead of navigating.
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        let policy = evaluateAppJumpShieldPolicy(for: url, in: webView, isMainFrame: isMain, isNewWindow: false)
        if policy == .cancel {
            decisionHandler(.cancel, preferences)
            return
        }
        if isMain {
            let method = (navigationAction.request.httpMethod ?? "GET").uppercased()
            let navType = navigationAction.navigationType
            if stripTrackingParams,
               method == "GET",
               (navType == .linkActivated || navType == .other),
               !ProfileFingerprintBypass.isBypassURL(url) {
                let cleaned = cleanTrackingParamsIfEnabled(url)
                if cleaned.absoluteString != url.absoluteString,
                   cleaned.absoluteString != tab?.lastCleanedRedirectURL {
                    tab?.lastCleanedRedirectURL = cleaned.absoluteString
                    let profiles = syncEngine?.profiles ?? [.defaultProfile]
                    let profile = profiles.first(where: { $0.id == tab?.profileId }) ?? .defaultProfile
                    decisionHandler(.cancel, preferences)
                    webView.load(makeNavigationRequest(for: cleaned, profile: profile))
                    return
                }
            }
            if url.absoluteString != tab?.lastCleanedRedirectURL {
                tab?.lastCleanedRedirectURL = nil
            }
            applyWebDarkAppearance(to: webView, url: url)
            if let tab, !tab.isDesktopMode {
                let profiles = syncEngine?.profiles ?? [.defaultProfile]
                let profile = profiles.first(where: { $0.id == tab.profileId }) ?? .defaultProfile
                if ProfileFingerprintBypass.isBypassURL(url) {
                    webView.customUserAgent = nil
                } else if ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: profile),
                          let ua = profile.fingerprint.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !ua.isEmpty {
                    webView.customUserAgent = ua
                } else {
                    webView.customUserAgent = nil
                }
            }
        }
        decisionHandler(policy, preferences)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        var didFinish = false
        let finish = {
            guard !didFinish else { return }
            didFinish = true
            completionHandler()
        }
        guard let presenter = topMostPresenter() else {
            finish()
            return
        }
        let host = frame.securityOrigin.host
        let title = host.isEmpty ? L10n.t("网页提示", "Page Alert") : host
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.t("好", "OK"), style: .default) { _ in
            finish()
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        var didFinish = false
        let finish: (Bool) -> Void = { confirmed in
            guard !didFinish else { return }
            didFinish = true
            completionHandler(confirmed)
        }
        guard let presenter = topMostPresenter() else {
            finish(false)
            return
        }
        let host = frame.securityOrigin.host
        let title = host.isEmpty ? L10n.t("确认操作", "Confirm") : host
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.t("取消", "Cancel"), style: .cancel) { _ in
            finish(false)
        })
        alert.addAction(UIAlertAction(title: L10n.t("确定", "OK"), style: .default) { _ in
            finish(true)
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        var didFinish = false
        let finish: (String?) -> Void = { value in
            guard !didFinish else { return }
            didFinish = true
            completionHandler(value)
        }
        guard let presenter = topMostPresenter() else {
            finish(nil)
            return
        }
        let host = frame.securityOrigin.host
        let title = host.isEmpty ? L10n.t("网页输入", "Prompt") : host
        let alert = UIAlertController(title: title, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = defaultText
        }
        alert.addAction(UIAlertAction(title: L10n.t("取消", "Cancel"), style: .cancel) { _ in
            finish(nil)
        })
        alert.addAction(UIAlertAction(title: L10n.t("确定", "OK"), style: .default) { [weak alert] _ in
            finish(alert?.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else {
            return nil
        }
        let isNewWin = (navigationAction.targetFrame == nil)
        let policy = evaluateAppJumpShieldPolicy(
            for: url,
            in: webView,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
            isNewWindow: isNewWin
        )
        if policy == .cancel {
            return nil
        }
        guard isNewWin else {
            webView.load(URLRequest(url: url))
            return nil
        }
        // Return a real WebView built from WebKit's configuration so `window.opener`,
        // postMessage back to the opener, POST targets and window.close() all work
        // (OAuth / payment popups depend on this).
        let sourceTab = tabs.first(where: { $0.webView === webView })
        let pid = sourceTab?.profileId ?? resolvedPreferredProfileId()
        let isPrivate = sourceTab?.isPrivate ?? false
        captureActiveSnapshot()
        let hasURL = !(url.absoluteString.isEmpty || url.absoluteString == "about:blank")
        let tab = BrowserTab(profileId: pid, initialURL: hasURL ? url : nil, isPrivate: isPrivate)
        tab.isPopup = true
        tab.isNewTab = false
        if !hasURL {
            tab.title = sourceTab?.title ?? tab.title
        }
        let popup = ensureWebView(for: tab, popupConfiguration: configuration)
        if let sourceTab, let idx = tabs.firstIndex(where: { $0.id == sourceTab.id }) {
            tabs.insert(tab, at: idx + 1)
        } else {
            tabs.append(tab)
        }
        skipAutoLazyLoadTabId = tab.id
        activeTabId = tab.id
        skipAutoLazyLoadTabId = nil
        applyWebDarkAppearance(to: popup, url: hasURL ? url : nil)
        scheduleSessionSave()
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        // WebKit only lets script close windows that script opened.
        guard let tab = tabs.first(where: { $0.webView === webView }), tab.isPopup else { return }
        closeTab(tab.id)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let method = space.authenticationMethod
        let isHTTPAuth = method == NSURLAuthenticationMethodHTTPBasic
            || method == NSURLAuthenticationMethodHTTPDigest
            || method == NSURLAuthenticationMethodNTLM
        guard isHTTPAuth, !space.isProxy() else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.previousFailureCount < 3, let presenter = topMostPresenter() else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        var didFinish = false
        let finish: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void = { disposition, cred in
            guard !didFinish else { return }
            didFinish = true
            completionHandler(disposition, cred)
        }
        let host = space.port != 0 && space.port != 443 && space.port != 80 ? "\(space.host):\(space.port)" : space.host
        let realm = (space.realm ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let insecure = (space.protocol ?? "").lowercased() == "http" && method == NSURLAuthenticationMethodHTTPBasic
        var message = realm.isEmpty ? host : "\(host)\n\(realm)"
        if insecure {
            message += "\n" + L10n.t("连接未加密，密码将以明文发送", "This connection is not secure; the password is sent in clear text")
        }
        if challenge.previousFailureCount > 0 {
            message += "\n" + L10n.t("用户名或密码不正确", "Incorrect username or password")
        }
        let alert = UIAlertController(title: L10n.t("需要登录", "Sign In Required"), message: message, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = L10n.t("用户名", "Username")
            field.textContentType = .username
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.text = challenge.proposedCredential?.user
        }
        alert.addTextField { field in
            field.placeholder = L10n.t("密码", "Password")
            field.textContentType = .password
            field.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: L10n.t("取消", "Cancel"), style: .cancel) { _ in
            finish(.cancelAuthenticationChallenge, nil)
        })
        alert.addAction(UIAlertAction(title: L10n.t("登录", "Sign In"), style: .default) { [weak alert] _ in
            let user = alert?.textFields?.first?.text ?? ""
            let pass = alert?.textFields?.last?.text ?? ""
            finish(.useCredential, URLCredential(user: user, password: pass, persistence: .forSession))
        })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disp.contains("attachment") {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    nonisolated func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let cleanName = DownloadPaths.sanitizedFilename(suggestedFilename, fallbackURL: response.url)
        let dest = DownloadPaths.uniqueDestination(for: cleanName)
        let dlKey = ObjectIdentifier(download)
        let sourceUrl = response.url?.absoluteString ?? ""
        let expectedLen = response.expectedContentLength
        Task { @MainActor [weak self, weak download] in
            guard let self else { return }
            let recId = UUID()
            let sourceWebView = download?.webView
            let fromPrivate = self.tabs.first(where: { $0.webView != nil && $0.webView === sourceWebView })?.isPrivate ?? false
            self.downloadMap[dlKey] = recId
            self.downloads.insert(
                DownloadRecord(
                    id: recId,
                    filename: dest.lastPathComponent,
                    sourceURL: sourceUrl,
                    localURL: dest,
                    byteCount: expectedLen > 0 ? expectedLen : 0,
                    status: .downloading,
                    errorMessage: nil,
                    createdAt: Date(),
                    isPrivate: fromPrivate
                ),
                at: 0
            )
            self.showToast(L10n.t("开始下载：\(dest.lastPathComponent)", "Downloading: \(dest.lastPathComponent)"))
        }
        completionHandler(dest)
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {
        let dlKey = ObjectIdentifier(download)
        Task { @MainActor [weak self] in
            guard let self, let recId = self.downloadMap.removeValue(forKey: dlKey),
                  let idx = self.downloads.firstIndex(where: { $0.id == recId }) else { return }
            self.downloads[idx].status = .completed
            if let path = self.downloads[idx].localURL?.path,
               let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                self.downloads[idx].byteCount = size.int64Value
            }
            self.showToast(L10n.t("下载完成：\(self.downloads[idx].filename)", "Downloaded: \(self.downloads[idx].filename)"))
        }
    }

    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let dlKey = ObjectIdentifier(download)
        let errText = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self, let recId = self.downloadMap.removeValue(forKey: dlKey),
                  let idx = self.downloads.firstIndex(where: { $0.id == recId }) else { return }
            self.downloads[idx].status = .failed
            self.downloads[idx].errorMessage = errText
            self.showToast(L10n.t("下载失败：\(self.downloads[idx].filename)", "Download failed: \(self.downloads[idx].filename)"))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let tab = tabs.first(where: { $0.webView === webView }) {
            tab.topBackdropColor = nil
            tab.loadError = nil
            menuCommandsByTabId.removeValue(forKey: tab.id.uuidString)
            if tab.id == activeTabId, !activeTabMenuCommands.isEmpty { activeTabMenuCommands = [] }
        }
        applyWebDarkAppearance(to: webView, url: webView.url)
        syncWebViewState(webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let tab = tabs.first(where: { $0.webView === webView }) {
            tab.topBackdropColor = nil
            tab.loadError = nil
            // A new document is live: suggestions for the previous page no longer apply.
            tab.matchedPasswords = []
            tab.showAutofillBar = false
        }
        applyWebDarkAppearance(to: webView, url: webView.url)
        let enabled = effectiveWebDarkEnabled(for: webView.url)
        let profile = (syncEngine?.profiles ?? [.defaultProfile]).first(where: { $0.id == tabs.first(where: { $0.webView === webView })?.profileId }) ?? .defaultProfile
        let jumpShieldOn = blockRogueAppJumps && profile.fingerprint.blockTrackers && !isHostAppJumpWhitelisted(webView.url)
        webView.evaluateJavaScript(
            "window.__prismSetWebDark && window.__prismSetWebDark(\(enabled ? "true" : "false")); window.__prismSampleTopColor && window.__prismSampleTopColor(true);",
            in: nil,
            in: .defaultClient,
            completionHandler: nil
        )
        let shieldCtrlJS = MediaSnifferScripts.controlEventDispatchJS(payloadJSON: "{\"appJumpShield\":\(jumpShieldOn ? "true" : "false")}")
        webView.evaluateJavaScript(shieldCtrlJS, in: nil, in: .page, completionHandler: nil)
        if devToolsActive {
            webView.evaluateJavaScript(MediaSnifferScripts.devToolsHookInstallJS, in: nil, in: .page, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.scrollView.refreshControl?.endRefreshing()
        applyWebDarkAppearance(to: webView, url: webView.url)
        let enabled = effectiveWebDarkEnabled(for: webView.url)
        var postLoadJS = "window.__prismSetWebDark && window.__prismSetWebDark(\(enabled ? "true" : "false")); window.__prismSampleTopColor && window.__prismSampleTopColor(true);"
        if let tab = tabs.first(where: { $0.webView === webView }),
           let pendingSeek = tab.pendingSeekSeconds,
           pendingSeek > 0 {
            postLoadJS += " window.__prismScheduleSeek && window.__prismScheduleSeek(\(pendingSeek));"
            tab.pendingSeekSeconds = nil
        }
        webView.evaluateJavaScript(postLoadJS, in: nil, in: .defaultClient, completionHandler: nil)
        syncWebViewState(webView)
        scheduleSessionSave()
        guard let tab = tabs.first(where: { $0.webView === webView }),
              let urlStr = webView.url?.absoluteString,
              !urlStr.isEmpty else { return }
        tab.loadError = nil
        if !tab.isPrivate, let syncEngine {
            let item = HistoryItem(
                id: UUID().uuidString,
                url: urlStr,
                title: webView.title ?? urlStr,
                profileId: tab.profileId,
                visitedAt: Date().timeIntervalSince1970 * 1000
            )
            syncEngine.recordHistoryVisit(item)
        }
        scheduleAutoTranslateIfNeeded(for: tab, webView: webView)
    }

    private func scheduleAutoTranslateIfNeeded(for tab: BrowserTab, webView: WKWebView) {
        guard autoTranslateEnglish,
              !tab.isNewTab,
              !tab.isTranslated,
              !translationTargetLang.lowercased().hasPrefix("en"),
              let url = webView.url ?? URL(string: tab.urlString),
              let host = normalizedHTTPHost(from: url),
              !autoTranslateDismissedHosts.contains(host) else {
            return
        }
        let capturedURL = url.absoluteString
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self, weak tab, weak webView] in
            guard let self, let tab, let webView,
                  self.autoTranslateEnglish,
                  !tab.isTranslated,
                  (webView.url?.absoluteString ?? tab.urlString) == capturedURL else {
                return
            }
            webView.evaluateJavaScript(TranslatorService.detectPageLanguageJS, in: nil, in: .defaultClient) { [weak self, weak tab, weak webView] res in
                guard case .success(let rawRes) = res,
                      let dict = rawRes as? [String: Any],
                      (dict["isLikelyEnglish"] as? Bool) == true else { return }
                Task { @MainActor in
                    guard let self, let tab, let webView,
                          self.activeTabId == tab.id,
                          !tab.isTranslated else { return }
                    self.performPageTranslation(in: tab, webView: webView, targetLang: self.translationTargetLang, isAuto: true)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        webView.scrollView.refreshControl?.endRefreshing()
        syncWebViewState(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView.scrollView.refreshControl?.endRefreshing()
        syncWebViewState(webView)
        let nsErr = error as NSError
        if (nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled)
            || (nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102) {
            return
        }
        let failingURL = (nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        if failingURL?.scheme?.lowercased() == "about" {
            return
        }
        let tab = tabs.first(where: { $0.webView === webView })
        let fallbackURLString = failingURL?.absoluteString ?? tab?.urlString ?? ""
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        let profile = profiles.first(where: { $0.id == tab?.profileId }) ?? .defaultProfile
        tab?.loadError = Self.classifyLoadError(nsErr, urlString: fallbackURLString, profile: profile)
    }

    func retryLoad(for tab: BrowserTab) {
        let targetStr = tab.loadError?.urlString ?? tab.urlString
        tab.loadError = nil
        if let url = URL(string: targetStr), !targetStr.isEmpty {
            load(url: url, in: tab)
        } else {
            tab.webView?.reload()
        }
    }

    func switchToSystemProxyAndRetry(for tab: BrowserTab) {
        let profiles = syncEngine?.profiles ?? [.defaultProfile]
        if var profile = profiles.first(where: { $0.id == tab.profileId }) {
            profile.proxyMode = .system
            syncEngine?.upsertProfile(profile)
            applyProfileChanges(profileId: profile.id, reloadLiveTabs: false)
            showToast(L10n.t("已切换为系统代理并重试", "Switched to System Proxy and retrying"))
        }
        retryLoad(for: tab)
    }

    private static func classifyLoadError(_ nsErr: NSError, urlString: String, profile: BrowserProfile) -> TabLoadError {
        let proxyMode = profile.proxyMode ?? .system
        let host = URL(string: urlString)?.host ?? urlString
        let msg = nsErr.localizedDescription
        let lowerMsg = msg.lowercased()

        let category: TabLoadErrorCategory = {
            if nsErr.domain == NSURLErrorDomain {
                switch nsErr.code {
                case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
                    return .offline
                case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                    return .dns
                case NSURLErrorTimedOut:
                    return .timeout
                case NSURLErrorServerCertificateHasBadDate,
                     NSURLErrorServerCertificateUntrusted,
                     NSURLErrorServerCertificateHasUnknownRoot,
                     NSURLErrorServerCertificateNotYetValid,
                     NSURLErrorClientCertificateRejected,
                     NSURLErrorSecureConnectionFailed:
                    return .ssl
                case NSURLErrorCannotConnectToHost:
                    return proxyMode == .custom ? .proxy : .refused
                default:
                    break
                }
            }
            if lowerMsg.contains("proxy") || lowerMsg.contains("socks") || (proxyMode == .custom && (lowerMsg.contains("connection") || lowerMsg.contains("refused"))) {
                return .proxy
            }
            if lowerMsg.contains("ssl") || lowerMsg.contains("certificate") || lowerMsg.contains("tls") {
                return .ssl
            }
            return .generic
        }()

        return TabLoadError(
            urlString: urlString,
            host: host,
            category: category,
            errorCode: nsErr.code,
            errorDomain: nsErr.domain,
            message: msg,
            profileId: profile.id,
            proxyMode: proxyMode,
            proxyRules: profile.proxyRules
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.scrollView.refreshControl?.endRefreshing()
        guard let tab = tabs.first(where: { $0.webView === webView }), !tab.isNewTab else { return }
        if activeTabId == tab.id {
            tab.isLoading = true
            showToast(L10n.t("网页渲染进程已自动恢复", "Web page process recovered"))
            webView.reload()
        } else {
            // Never reload background tabs after Jetsam termination (prevents cascading OOM reload storm).
            // Hibernate cleanly preserving snapshot/title/url so switching back wakes lazily.
            tab.hibernate()
        }
    }

    func syncWebViewState(_ webView: WKWebView) {
        guard let tab = tabs.first(where: { $0.webView === webView }) else { return }
        tab.title = webView.title?.isEmpty == false ? (webView.title ?? tab.urlString) : (webView.url?.host ?? L10n.t("加载中...", "Loading..."))
        tab.urlString = webView.url?.absoluteString ?? tab.urlString
        tab.isLoading = webView.isLoading
        tab.estimatedProgress = webView.estimatedProgress
        tab.canGoBack = webView.canGoBack
        tab.canGoForward = webView.canGoForward
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "prismGmBridge" {
            handleUserscriptBridgeMessage(message)
            return
        }
        if message.name == "prismTopColor" {
            guard let body = message.body as? [String: Any],
                  let r = body["r"] as? Double,
                  let g = body["g"] as? Double,
                  let b = body["b"] as? Double,
                  let webView = message.webView else { return }
            let color = UIColor(
                red: CGFloat(min(255, max(0, r))) / 255.0,
                green: CGFloat(min(255, max(0, g))) / 255.0,
                blue: CGFloat(min(255, max(0, b))) / 255.0,
                alpha: 1.0
            )
            applySampledTopColor(color, to: webView)
            return
        }

        guard message.name == "prismBridge",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              let payload = body["payload"] as? [String: Any] else { return }
        let webView = message.webView
        guard let tab = tabs.first(where: { $0.webView === webView }) else { return }

        switch type {
        case "userGesture":
            tab.markUserInteraction()
        case "media":
            // Relayed from the page world: bound sizes and keep only http(s) URLs.
            guard let url = payload["url"] as? String,
                  url.count <= 4096,
                  url.lowercased().hasPrefix("http"),
                  let ext = payload["ext"] as? String,
                  ext.count <= 8 else { return }
            let title = String(((payload["title"] as? String) ?? tab.title).prefix(300))
            if !tab.sniffedMedia.contains(where: { $0.url == url }) {
                tab.sniffedMedia.insert(SniffedMediaItem(url: url, mediaExt: ext, title: title, pageUrl: tab.urlString), at: 0)
                if tab.sniffedMedia.count > 200 { tab.sniffedMedia.removeLast() }
            }
        case "console":
            // The page-world hook only reports while DevTools is open; ignore forged traffic otherwise.
            guard devToolsActive else { return }
            let level = String(((payload["level"] as? String) ?? "log").prefix(8))
            let msg = String(((payload["message"] as? String) ?? "").prefix(600))
            tab.consoleLogs.append(ConsoleLogEntry(level: level, message: msg))
            if tab.consoleLogs.count > 200 { tab.consoleLogs.removeFirst() }
            tab.devToolsRevision += 1
        case "network":
            guard devToolsActive else { return }
            let method = String(((payload["method"] as? String) ?? "GET").prefix(16))
            let url = String(((payload["url"] as? String) ?? "").prefix(2048))
            let status = (payload["status"] as? Int) ?? 0
            let duration = (payload["durationMs"] as? Int) ?? 0
            tab.networkLogs.insert(NetworkLogEntry(method: method, url: url, status: status, durationMs: duration), at: 0)
            if tab.networkLogs.count > 200 { tab.networkLogs.removeLast() }
            tab.devToolsRevision += 1
        case "videoState":
            let nextHasVideo = (payload["hasVideo"] as? Bool) ?? false
            let nextPaused = (payload["paused"] as? Bool) ?? true
            let nextRate = (payload["rate"] as? Double) ?? 1.0
            tab.videoSeconds = (payload["currentTime"] as? Double) ?? 0
            tab.videoDuration = (payload["duration"] as? Double) ?? 0
            if tab.hasVideo != nextHasVideo { tab.hasVideo = nextHasVideo }
            if tab.videoPaused != nextPaused { tab.videoPaused = nextPaused }
            if tab.playbackRate != nextRate { tab.playbackRate = nextRate }
            if nextHasVideo {
                if !nextPaused {
                    BackgroundMediaController.shared.activateAudioSessionIfNeeded()
                }
                if let pendingSeek = tab.pendingSeekSeconds, pendingSeek > 0 {
                    tab.pendingSeekSeconds = nil
                    webView?.evaluateJavaScript("window.__prismScheduleSeek && window.__prismScheduleSeek(\(pendingSeek));", in: nil, in: .defaultClient, completionHandler: nil)
                }
                let host = URL(string: tab.urlString)?.host ?? "Prism"
                BackgroundMediaController.shared.updateNowPlaying(
                    title: tab.title,
                    host: host,
                    duration: tab.videoDuration,
                    elapsed: tab.videoSeconds,
                    playing: !nextPaused
                )
            }
        case "passwordFocus":
            guard let trusted = trustedOrigin(from: message), let syncEngine else { return }
            let matches = syncEngine.passwords.filter { entry in
                Self.credentialHostMatches(storedOrigin: entry.origin, pageHost: trusted.host)
            }
            tab.matchedPasswords = matches
            let shouldShow = !matches.isEmpty
            if tab.showAutofillBar != shouldShow {
                // Slight delay ensures WKContentView finishes first-responder keyboard presentation uninterrupted
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak tab] in
                    guard let tab else { return }
                    if tab.showAutofillBar != !tab.matchedPasswords.isEmpty {
                        tab.showAutofillBar = !tab.matchedPasswords.isEmpty
                    }
                }
            }
        case "passwordCapture":
            guard !tab.isPrivate,
                  let trusted = trustedOrigin(from: message),
                  let password = payload["password"] as? String,
                  !password.isEmpty else { return }
            let username = (payload["username"] as? String) ?? ""
            tab.pendingPasswordSave = (origin: trusted.origin, username: username, password: password)
        default:
            break
        }
    }

    func invokeUserscriptMenuCommand(_ menuId: String) {
        guard let wv = activeTab?.webView else { return }
        let idData = (try? JSONSerialization.data(withJSONObject: [menuId])) ?? Data("[\"\"]".utf8)
        let idArr = String(data: idData, encoding: .utf8) ?? "[\"\"]"
        // Isolated-world scripts are called directly; page-world scripts receive a DOM event
        // dispatched from the isolated world (nothing is evaluated in the page world).
        let js = "window.__prismGmMenuInvoke && window.__prismGmMenuInvoke((\(idArr))[0]);"
            + "document.dispatchEvent(new CustomEvent(\(Self.jsStringLiteral(MediaSnifferScripts.gmMenuEventName)), { detail: (\(idArr))[0] }));"
        wv.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
    }

    func enqueueDirectDownload(url: URL, profileId: String, filename: String?, headers: [String: String]?, referer: String?, isPrivate: Bool = false) async -> (ok: Bool, downloadId: String?, error: String?) {
        var req = URLRequest(url: url)
        if let headers {
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        }
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        let recId = UUID()
        let cleanName = DownloadPaths.sanitizedFilename(filename, fallbackURL: url)
        downloads.insert(DownloadRecord(id: recId, filename: cleanName, sourceURL: url.absoluteString, localURL: nil, byteCount: 0, status: .downloading, errorMessage: nil, createdAt: Date(), isPrivate: isPrivate), at: 0)
        showToast(L10n.t("开始下载：\(cleanName)", "Downloading: \(cleanName)"))
        do {
            let session = ProfileNetworkSessions.shared.session(for: profileFor(id: profileId), isPrivate: isPrivate)
            let (tmpUrl, _) = try await session.download(for: req)
            let dest = DownloadPaths.uniqueDestination(for: cleanName)
            try FileManager.default.moveItem(at: tmpUrl, to: dest)
            if let idx = downloads.firstIndex(where: { $0.id == recId }) {
                downloads[idx].status = .completed
                downloads[idx].localURL = dest
                downloads[idx].filename = dest.lastPathComponent
                if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path), let size = attrs[.size] as? NSNumber {
                    downloads[idx].byteCount = size.int64Value
                }
            }
            showToast(L10n.t("下载完成：\(dest.lastPathComponent)", "Downloaded: \(dest.lastPathComponent)"))
            return (true, recId.uuidString, nil)
        } catch {
            if let idx = downloads.firstIndex(where: { $0.id == recId }) {
                downloads[idx].status = .failed
                downloads[idx].errorMessage = error.localizedDescription
            }
            return (false, recId.uuidString, error.localizedDescription)
        }
    }

    private func handleUserscriptBridgeMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String,
              let scriptId = body["scriptId"] as? String else { return }
        guard let tok = body["token"] as? String,
              UserscriptRuntime.shared.isValidBridgeToken(tok, scriptId: scriptId) else {
            return
        }
        // The identity comes from the tab that sent the message, never from the page payload,
        // so a script cannot read or write another identity's storage or network session.
        guard let sourceTab = tabs.first(where: { $0.webView === message.webView }) else { return }
        let profileId = sourceTab.profileId
        // Every GM message now arrives in the isolated world; requests from page-world scripts
        // are relayed by the bridge script and flagged so replies go back as a DOM event.
        guard message.world == .defaultClient else { return }
        let viaPage = (body["__viaPage"] as? Bool) == true

        switch action {
        case "setValue":
            guard let key = body["key"] as? String else { return }
            UserscriptStorageStore.shared.setValue(profileId: profileId, scriptId: scriptId, key: key, value: body["value"])
            scheduleUserscriptStorageRefresh(profileId: profileId)
        case "deleteValue":
            guard let key = body["key"] as? String else { return }
            UserscriptStorageStore.shared.deleteValue(profileId: profileId, scriptId: scriptId, key: key)
            scheduleUserscriptStorageRefresh(profileId: profileId)
        case "openInTab":
            guard let rawUrl = body["url"] as? String,
                  let url = URL(string: rawUrl),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            let activate = (body["activate"] as? Bool) ?? true
            createTab(url: url, profileId: profileId, isPrivate: sourceTab.isPrivate, activate: activate)
        case "setClipboard":
            if let text = body["text"] as? String {
                UIPasteboard.general.string = text
            }
        case "notify":
            let text = (body["text"] as? String) ?? ""
            let title = (body["title"] as? String) ?? ""
            let msg = title.isEmpty ? text : "\(title): \(text)"
            if !msg.isEmpty { showToast(msg) }
        case "registerMenuCommand":
            guard let menuId = body["menuId"] as? String,
                  let caption = body["caption"] as? String,
                  let wv = message.webView,
                  let tab = tabs.first(where: { $0.webView === wv }) else { return }
            let scriptName = (body["scriptName"] as? String) ?? ""
            let accessKey = body["accessKey"] as? String
            let tid = tab.id.uuidString
            var list = menuCommandsByTabId[tid] ?? []
            let entry = UserscriptMenuCommand(tabId: tid, scriptId: scriptId, scriptName: scriptName, menuId: menuId, caption: caption, accessKey: accessKey)
            if let idx = list.firstIndex(where: { $0.menuId == menuId }) { list[idx] = entry } else { list.append(entry) }
            menuCommandsByTabId[tid] = list
            if tab.id == activeTabId { activeTabMenuCommands = list }
        case "unregisterMenuCommand":
            guard let menuId = body["menuId"] as? String,
                  let wv = message.webView,
                  let tab = tabs.first(where: { $0.webView === wv }) else { return }
            let tid = tab.id.uuidString
            var list = menuCommandsByTabId[tid] ?? []
            list.removeAll { $0.menuId == menuId }
            menuCommandsByTabId[tid] = list
            if tab.id == activeTabId { activeTabMenuCommands = list }
        case "download":
            guard let reqId = body["reqId"] as? String,
                  let rawUrl = body["url"] as? String,
                  let url = URL(string: rawUrl),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            let fname = body["name"] as? String
            let headers = body["headers"] as? [String: String]
            let referer = body["referer"] as? String
            weak var targetWebView = message.webView
            let isPrivate = sourceTab.isPrivate
            let replyFrame = message.frameInfo
            Task { @MainActor in
                let res = await self.enqueueDirectDownload(url: url, profileId: profileId, filename: fname, headers: headers, referer: referer, isPrivate: isPrivate)
                var payload: [String: Any] = ["ok": res.ok]
                if let did = res.downloadId { payload["downloadId"] = did }
                if let err = res.error { payload["error"] = err }
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8),
                      let reqIdData = try? JSONSerialization.data(withJSONObject: [reqId]),
                      let reqIdArrStr = String(data: reqIdData, encoding: .utf8) else { return }
                let js = Self.gmReplyJS(reqIdArrStr: reqIdArrStr, payloadJSON: jsonStr, viaPage: viaPage)
                targetWebView?.evaluateJavaScript(js, in: replyFrame, in: .defaultClient, completionHandler: nil)
            }
        case "xhr":
            guard let reqId = body["reqId"] as? String,
                  let rawUrl = body["url"] as? String,
                  let url = URL(string: rawUrl),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            let method = ((body["method"] as? String) ?? "GET").uppercased()
            let headers = (body["headers"] as? [String: String]) ?? [:]
            let dataStr = body["data"] as? String
            let timeoutSec = min(60.0, max(1.0, ((body["timeout"] as? Double) ?? 15000.0) / 1000.0))
            let responseType = ((body["responseType"] as? String) ?? "text").lowercased()
            let anonymous = (body["anonymous"] as? Bool) ?? false
            weak var targetWebView = message.webView

            var req = URLRequest(url: url, timeoutInterval: timeoutSec)
            req.httpMethod = method
            req.httpShouldHandleCookies = !anonymous
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if let dataStr, method != "GET", method != "HEAD" {
                req.httpBody = dataStr.data(using: .utf8)
            }
            let session = ProfileNetworkSessions.shared.session(for: profileFor(id: profileId), isPrivate: sourceTab.isPrivate)
            let replyFrame = message.frameInfo

            Task.detached {
                var resultPayload: [String: Any]
                do {
                    let (data, resp) = try await session.data(for: req)
                    let http = resp as? HTTPURLResponse
                    var rawHeaders: [String] = []
                    http?.allHeaderFields.forEach { k, v in
                        rawHeaders.append("\(k): \(v)")
                    }
                    let isBinary = (responseType == "arraybuffer" || responseType == "blob")
                    resultPayload = [
                        "ok": true,
                        "status": http?.statusCode ?? 200,
                        "statusText": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 200),
                        "finalUrl": resp.url?.absoluteString ?? rawUrl,
                        "responseHeaders": rawHeaders.joined(separator: "\r\n"),
                        "responseText": isBinary ? "" : (String(data: data, encoding: .utf8) ?? ""),
                    ]
                    if isBinary {
                        resultPayload["base64Body"] = data.base64EncodedString()
                    }
                } catch {
                    resultPayload = [
                        "ok": false,
                        "status": 0,
                        "statusText": "",
                        "finalUrl": rawUrl,
                        "responseHeaders": "",
                        "responseText": "",
                        "error": error.localizedDescription,
                    ]
                }
                guard let jsonData = try? JSONSerialization.data(withJSONObject: resultPayload),
                      let jsonStr = String(data: jsonData, encoding: .utf8),
                      let reqIdData = try? JSONSerialization.data(withJSONObject: [reqId]),
                      let reqIdArrStr = String(data: reqIdData, encoding: .utf8) else { return }
                let js = TabManager.gmReplyJS(reqIdArrStr: reqIdArrStr, payloadJSON: jsonStr, viaPage: viaPage)
                await MainActor.run {
                    targetWebView?.evaluateJavaScript(js, in: replyFrame, in: .defaultClient, completionHandler: nil)
                }
            }
        default:
            break
        }
    }

    nonisolated static func jsStringLiteral(_ s: String) -> String {
        (try? JSONSerialization.data(withJSONObject: [s])).flatMap { String(data: $0, encoding: .utf8) }.map { "(\($0))[0]" } ?? "\"\""
    }

    /// Reply JS for a GM request, always evaluated in the isolated world of the requesting frame.
    nonisolated static func gmReplyJS(reqIdArrStr: String, payloadJSON: String, viaPage: Bool) -> String {
        if viaPage {
            let ev = jsStringLiteral(MediaSnifferScripts.gmResponseEventName)
            return "document.dispatchEvent(new CustomEvent(\(ev), { detail: JSON.stringify({ reqId: \(reqIdArrStr)[0], payload: \(payloadJSON) }) }));"
        }
        return "window.__prismGmXhrCallback && window.__prismGmXhrCallback(\(reqIdArrStr)[0], \(payloadJSON));"
    }

    private func trustedOrigin(from message: WKScriptMessage) -> (origin: String, host: String)? {
        let sec = message.frameInfo.securityOrigin
        let scheme = sec.protocol.lowercased()
        let host = sec.host.lowercased()
        guard (scheme == "http" || scheme == "https"), !host.isEmpty else {
            return nil
        }
        let defaultPort = (scheme == "https" ? 443 : 80)
        let framePort = sec.port != 0 ? sec.port : defaultPort

        if !message.frameInfo.isMainFrame {
            guard let mainURL = message.webView?.url,
                  let mainScheme = mainURL.scheme?.lowercased(),
                  let mainHost = mainURL.host?.lowercased() else {
                return nil
            }
            let mainDefaultPort = (mainScheme == "https" ? 443 : 80)
            let mainPort = mainURL.port ?? mainDefaultPort
            guard mainScheme == scheme && mainHost == host && mainPort == framePort else {
                return nil
            }
        }

        let canonicalOrigin = (sec.port != 0 && sec.port != defaultPort)
            ? "\(scheme)://\(host):\(sec.port)"
            : "\(scheme)://\(host)"
        return (canonicalOrigin, host)
    }

    // MARK: - URL Parsing

    private func resolveUserInputToURL(_ raw: String) -> URL? {
        if raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://") {
            return URL(string: raw)
        }
        if !raw.contains(" "), raw.contains("."), !raw.hasPrefix(".") {
            return URL(string: "https://\(raw)")
        }
        return searchEngine.searchURL(for: raw)
    }

    func syncClipboardChangeCount() {
        lastClipboardChangeCount = UIPasteboard.general.changeCount
    }

    func extractHTTPURL(from text: String) -> URL? {
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(location: 0, length: text.utf16.count)
            if let match = detector.firstMatch(in: text, options: [], range: range),
               let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }
}

private enum WebDarkModeScripts {
    static func documentStartSource(
        themeMode: String,
        followThemeDark: Bool,
        whitelistHosts: Set<String>
    ) -> String {
        let whitelistArray = Array(whitelistHosts).sorted()
        let whitelistJSON: String = {
            guard let data = try? JSONEncoder().encode(whitelistArray),
                  let str = String(data: data, encoding: .utf8) else {
                return "[]"
            }
            return str
        }()
        let followBool = followThemeDark ? "true" : "false"

        return """
        (function() {
          \(ProfileFingerprintBypass.jsBypassCheckSnippet)
          if (window.__prismWebDarkStartInstalled) return;
          window.__prismWebDarkStartInstalled = true;

          window.__prismThemeMode = "\(themeMode)";
          window.__prismFollowDark = \(followBool);
          window.__prismWhitelist = new Set(\(whitelistJSON));

          const computeEnabledNow = () => {
            const host = (location.hostname || '').toLowerCase();
            const isHttp = location.protocol === 'http:' || location.protocol === 'https:';
            if (!window.__prismFollowDark) return false;
            if (isHttp && window.__prismWhitelist.has(host)) return false;
            if (window.__prismThemeMode === 'dark') return true;
            if (window.__prismThemeMode === 'light') return false;
            return Boolean(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);
          };

          window.__prismComputeWebDarkEnabled = computeEnabledNow;
          window.__prismWebDarkEnabled = computeEnabledNow();

          // Stealth: no ids, data-* attributes or other named markers in the page DOM.
          // Dark state lives in this isolated world; the filter is a constructed sheet whose
          // text is swapped on/off, so nothing on <html> changes and nothing is named "prism".
          const DARK_CSS = `
            :root {
              background-color: #ffffff !important;
              filter: invert(0.92) hue-rotate(180deg) contrast(0.96) !important;
            }
            :root img, :root video, :root picture, :root canvas, :root iframe {
              filter: invert(1) hue-rotate(180deg) contrast(1.04) !important;
            }
            :root:has(:fullscreen), :root:has(:-webkit-full-screen) {
              filter: none !important;
            }
          `;
          let darkState = null;
          let darkSheet = null;
          let darkStyleEl = null;
          let ownMeta = null;

          function applyDarkText() {
            const text = darkState === '1' ? DARK_CSS : '';
            try {
              if (darkSheet) darkSheet.replaceSync(text);
              else if (darkStyleEl) darkStyleEl.textContent = text;
            } catch (_) {}
          }

          function isStyleAttached() {
            try {
              if (darkSheet) return Array.prototype.includes.call(document.adoptedStyleSheets || [], darkSheet);
              return Boolean(darkStyleEl && darkStyleEl.isConnected);
            } catch (_) { return false; }
          }

          function ensureDarkStyle() {
            if (isStyleAttached()) return;
            try {
              if (typeof CSSStyleSheet === 'function' && 'adoptedStyleSheets' in document) {
                if (!darkSheet) darkSheet = new CSSStyleSheet();
                document.adoptedStyleSheets = [...document.adoptedStyleSheets, darkSheet];
                applyDarkText();
                return;
              }
            } catch (_) { darkSheet = null; }
            const target = document.head || document.documentElement;
            if (!target) return;
            if (!darkStyleEl) darkStyleEl = document.createElement('style');
            target.appendChild(darkStyleEl);
            applyDarkText();
          }

          function setState(next) {
            darkState = next === '1' || next === '0' ? next : null;
            if (darkState === '1') ensureDarkStyle();
            applyDarkText();
          }

          function ensureColorSchemeMeta(on) {
            if (!on) {
              if (ownMeta) ownMeta.remove();
              ownMeta = null;
              return;
            }
            const metas = document.querySelectorAll('meta[name="color-scheme"]');
            for (let i = 0; i < metas.length; i += 1) {
              if (metas[i] !== ownMeta) return;
            }
            if (ownMeta && ownMeta.isConnected) return;
            const target = document.head || document.documentElement;
            if (!target) return;
            ownMeta = ownMeta || document.createElement('meta');
            ownMeta.setAttribute('name', 'color-scheme');
            ownMeta.setAttribute('content', 'dark light');
            target.appendChild(ownMeta);
          }

          if (window.__prismWebDarkEnabled && document.documentElement) {
            ensureColorSchemeMeta(true);
            // Lock Pre-Paint dark mode immediately at documentStart BEFORE first body paint (0ms no white flash)
            setState('1');
          }

          window.__prismWebDarkEnsure = {
            ensureColorSchemeMeta,
            ensureDarkStyle,
            isStyleAttached,
            getState: () => darkState,
            setState,
            getOwnMeta: () => ownMeta
          };
        })();
        """
    }

    static func documentEndSource() -> String {
        return """
        (function() {
          \(ProfileFingerprintBypass.jsBypassCheckSnippet)
          if (window.__prismWebDarkEndInstalled) return;
          window.__prismWebDarkEndInstalled = true;

          const helper = window.__prismWebDarkEnsure || {
            ensureColorSchemeMeta: function() {},
            ensureDarkStyle: function() {},
            isStyleAttached: function() { return true; },
            getState: function() { return null; },
            setState: function() {},
            getOwnMeta: function() { return null; }
          };

          let isApplyingInternal = false;
          const observedPendingLinks = new WeakSet();

          function parseCssRgb(raw) {
            if (!raw || typeof raw !== 'string') return null;
            let m = raw.match(/rgba?\\(\\s*([\\d.]+)\\s*,\\s*([\\d.]+)\\s*,\\s*([\\d.]+)(?:\\s*,\\s*([\\d.]+))?\\s*\\)/i);
            if (!m) {
              m = raw.match(/rgba?\\(\\s*([\\d.]+)\\s+([\\d.]+)\\s+([\\d.]+)(?:\\s*\\/\\s*([\\d.]+%?))?\\s*\\)/i);
            }
            if (!m) return null;
            const r = Number(m[1]);
            const g = Number(m[2]);
            const b = Number(m[3]);
            let a = 1;
            if (m[4] !== undefined) {
              a = String(m[4]).endsWith('%') ? parseFloat(m[4]) / 100 : Number(m[4]);
            }
            if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b) || !Number.isFinite(a)) return null;
            if (a <= 0.15) return null;
            const luminance = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
            return { r, g, b, a, luminance };
          }

          function resolveCssColorString(colorStr) {
            if (!colorStr) return null;
            const direct = parseCssRgb(colorStr);
            if (direct) return direct;
            const root = document.body || document.documentElement;
            if (!root) return null;
            const probe = document.createElement('div');
            probe.style.cssText = 'position:fixed;visibility:hidden;pointer-events:none;background-color:' + colorStr + ';';
            root.appendChild(probe);
            const computed = getComputedStyle(probe).backgroundColor;
            probe.remove();
            return parseCssRgb(computed);
          }

          function compensateDarkFilter(rgb) {
            const inv = (v) => {
              const n = Math.min(1, Math.max(0, v / 255));
              return n * 0.08 + (1 - n) * 0.92;
            };
            const r1 = inv(rgb.r);
            const g1 = inv(rgb.g);
            const b1 = inv(rgb.b);
            const r2 = -0.574 * r1 + 1.430 * g1 + 0.144 * b1;
            const g2 =  0.426 * r1 + 0.430 * g1 + 0.144 * b1;
            const b2 =  0.426 * r1 + 1.430 * g1 - 0.856 * b1;
            const ctr = (v) => Math.max(0, Math.min(255, Math.round(((v - 0.5) * 0.96 + 0.5) * 255)));
            return { r: ctr(r2), g: ctr(g2), b: ctr(b2) };
          }

          function isDarkSchemeActive() {
            if (window.__prismThemeMode === 'dark') return true;
            if (window.__prismThemeMode === 'light') return false;
            return Boolean(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);
          }

          function hasPendingStylesheets() {
            let pending = false;
            const links = document.querySelectorAll('link[rel~="stylesheet"]');
            for (let i = 0; i < links.length; i += 1) {
              const ln = links[i];
              if (!ln.disabled && !ln.sheet) {
                pending = true;
                if (!observedPendingLinks.has(ln)) {
                  observedPendingLinks.add(ln);
                  ln.addEventListener('load', () => evaluateAndApply(true, true), { once: true });
                  ln.addEventListener('error', () => evaluateAndApply(false, true), { once: true });
                }
              }
            }
            return pending;
          }

          function isAlreadyDarkPage() {
            const root = document.documentElement;
            if (!root) return false;

            isApplyingInternal = true;
            const prevState = helper.getState();
            if (prevState === '1') {
              helper.setState(null);
            }
            // Temporarily detach our own injected color-scheme meta so we never spoof our own colorScheme detection!
            const ownMeta = helper.getOwnMeta();
            const ownMetaParent = ownMeta ? ownMeta.parentNode : null;
            const ownMetaNext = ownMeta ? ownMeta.nextSibling : null;
            if (ownMeta && ownMetaParent) {
              ownMeta.remove();
            }

            let foundDarkBg = false;
            let foundLightBg = false;

            try {
              const candidates = [];
              if (document.body) candidates.push(document.body);
              candidates.push(root);
              const mainEl = document.querySelector('main, #app, #root, #__next, #content, ytd-app');
              if (mainEl) candidates.push(mainEl);
              if (typeof document.elementFromPoint === 'function' && window.innerWidth > 20 && window.innerHeight > 20) {
                let ptEl = document.elementFromPoint(Math.floor(window.innerWidth * 0.5), Math.min(180, Math.floor(window.innerHeight * 0.35)));
                while (ptEl && ptEl !== document.body && ptEl !== root && candidates.length < 10) {
                  candidates.push(ptEl);
                  ptEl = ptEl.parentElement;
                }
              }

              for (let i = 0; i < candidates.length; i += 1) {
                const el = candidates[i];
                if (!el) continue;
                const parsed = parseCssRgb(getComputedStyle(el).backgroundColor);
                if (!parsed) continue;
                if (parsed.luminance < 0.38) {
                  foundDarkBg = true;
                } else {
                  foundLightBg = true;
                }
                break;
              }

              if (foundDarkBg) return true;
              if (foundLightBg) return false;

              // Transparent background while external CSS is still downloading -> keep dark invert locked!
              if (hasPendingStylesheets()) return false;

              const nativeMeta = Array.prototype.find.call(document.querySelectorAll('meta[name="color-scheme"]'), (m) => m !== ownMeta);
              const metaCS = nativeMeta ? (nativeMeta.getAttribute('content') || '').toLowerCase() : '';
              const rootCS = (getComputedStyle(root).colorScheme || '').toLowerCase();
              return metaCS.includes('dark') || rootCS.includes('dark');
            } finally {
              if (ownMeta && ownMetaParent && !ownMeta.isConnected) {
                try { ownMetaParent.insertBefore(ownMeta, ownMetaNext && ownMetaNext.parentNode === ownMetaParent ? ownMetaNext : null); } catch (_) {}
              }
              if (prevState === '1' && window.__prismWebDarkEnabled) {
                helper.setState('1');
              }
              isApplyingInternal = false;
            }
          }

          let lastPostedTopKey = '';
          function sampleAndPostTopColor(forcePost) {
            try {
              const root = document.documentElement;
              const filterActive = helper.getState() === '1';
              let sampled = null;

              const metas = document.querySelectorAll('meta[name="theme-color"]');
              for (let i = 0; i < metas.length; i += 1) {
                const m = metas[i];
                const media = (m.getAttribute('media') || '').trim();
                if (media && window.matchMedia && !window.matchMedia(media).matches) {
                  continue;
                }
                const c = resolveCssColorString((m.getAttribute('content') || '').trim());
                if (c) {
                  sampled = c;
                  break;
                }
              }

              if (!sampled && typeof document.elementFromPoint === 'function' && window.innerWidth > 10) {
                const sx = Math.max(0, Math.floor(window.innerWidth / 2));
                const probeY = [2, 12];
                for (let p = 0; p < probeY.length && !sampled; p += 1) {
                  let el = document.elementFromPoint(sx, probeY[p]);
                  while (el) {
                    const c = parseCssRgb(getComputedStyle(el).backgroundColor);
                    if (c) {
                      sampled = c;
                      break;
                    }
                    el = el.parentElement;
                  }
                }
              }

              if (!sampled && document.body) {
                sampled = parseCssRgb(getComputedStyle(document.body).backgroundColor);
              }
              if (!sampled && root) {
                sampled = parseCssRgb(getComputedStyle(root).backgroundColor);
              }

              if (sampled && filterActive) {
                sampled = compensateDarkFilter(sampled);
              }

              if (!sampled) {
                if (filterActive) {
                  sampled = { r: 25, g: 26, b: 28 };
                } else if (isDarkSchemeActive()) {
                  sampled = { r: 25, g: 26, b: 28 };
                } else {
                  sampled = { r: 255, g: 255, b: 255 };
                }
              }

              const outR = Math.round(sampled.r);
              const outG = Math.round(sampled.g);
              const outB = Math.round(sampled.b);
              const key = outR + ',' + outG + ',' + outB;
              if (!forcePost && key === lastPostedTopKey) return;
              lastPostedTopKey = key;
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.prismTopColor) {
                window.webkit.messageHandlers.prismTopColor.postMessage({ r: outR, g: outG, b: outB });
              }
            } catch (e) {}
          }

          window.__prismSampleTopColor = function(forcePost) {
            sampleAndPostTopColor(Boolean(forcePost));
          };

          let cachedNativeDark = null;
          let lastEvaluatedUrl = '';

          function evaluateAndApply(forceTopColor, forceRecheck) {
            const root = document.documentElement;
            if (!root) return;

            const currentUrl = location.href;
            if (currentUrl !== lastEvaluatedUrl) {
              cachedNativeDark = null;
              lastEvaluatedUrl = currentUrl;
            }

            isApplyingInternal = true;
            try {
              if (!window.__prismWebDarkEnabled) {
                helper.ensureColorSchemeMeta(false);
                helper.setState(null);
                sampleAndPostTopColor(Boolean(forceTopColor));
                return;
              }

              helper.ensureColorSchemeMeta(true);
              helper.ensureDarkStyle();
              let isDarkNative;
              if (!forceRecheck && cachedNativeDark !== null) {
                isDarkNative = cachedNativeDark;
              } else {
                isDarkNative = isAlreadyDarkPage();
                if (!hasPendingStylesheets()) {
                  cachedNativeDark = isDarkNative;
                }
              }
              helper.setState(isDarkNative ? '0' : '1');
              sampleAndPostTopColor(Boolean(forceTopColor));
            } finally {
              isApplyingInternal = false;
            }
          }

          window.__prismSyncConfig = function(themeMode, followDark, whitelistArr) {
            window.__prismThemeMode = themeMode || 'system';
            window.__prismFollowDark = Boolean(followDark);
            window.__prismWhitelist = new Set(Array.isArray(whitelistArr) ? whitelistArr : []);
          };

          window.__prismSetWebDark = function(enabled) {
            window.__prismWebDarkEnabled = Boolean(enabled);
            cachedNativeDark = null;
            evaluateAndApply(true, true);
          };

          window.__prismOnTraitChanged = function() {
            if (typeof window.__prismComputeWebDarkEnabled === 'function') {
              window.__prismWebDarkEnabled = window.__prismComputeWebDarkEnabled();
            }
            cachedNativeDark = null;
            evaluateAndApply(true, true);
            if (typeof requestAnimationFrame === 'function') {
              requestAnimationFrame(() => evaluateAndApply(true, true));
            }
          };

          // Full lifecycle healing: DOMContentLoaded + window.load + pageshow (BFCache back/forward)
          evaluateAndApply(true, true);
          if (typeof requestAnimationFrame === 'function') {
            requestAnimationFrame(() => evaluateAndApply(true, false));
          }
          setTimeout(() => evaluateAndApply(false, cachedNativeDark === null), 350);

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', () => evaluateAndApply(true, true), { once: true });
          }
          window.addEventListener('load', () => {
            cachedNativeDark = null;
            evaluateAndApply(true, true);
          });
          window.addEventListener('pageshow', () => {
            if (typeof window.__prismComputeWebDarkEnabled === 'function') {
              window.__prismWebDarkEnabled = window.__prismComputeWebDarkEnabled();
            }
            cachedNativeDark = null;
            evaluateAndApply(true, true);
          });

          if (window.matchMedia) {
            const darkMQ = window.matchMedia('(prefers-color-scheme: dark)');
            const onMediaChange = () => window.__prismOnTraitChanged();
            if (typeof darkMQ.addEventListener === 'function') {
              darkMQ.addEventListener('change', onMediaChange);
            } else if (typeof darkMQ.addListener === 'function') {
              darkMQ.addListener(onMediaChange);
            }
          }

          let rafScheduled = false;
          const scheduleHealingPass = (forceRecheck) => {
            if (isApplyingInternal || rafScheduled) return;
            rafScheduled = true;
            const runPass = () => {
              rafScheduled = false;
              evaluateAndApply(false, Boolean(forceRecheck));
            };
            if (typeof requestAnimationFrame === 'function') {
              requestAnimationFrame(runPass);
            } else {
              setTimeout(runPass, 16);
            }
          };

          // Self-healing MutationObserver guarding head + documentElement with O(1) fast-path short-circuit
          if (typeof MutationObserver === 'function') {
            const mo = new MutationObserver(() => {
              if (isApplyingInternal) return;
              const root = document.documentElement;
              const urlChanged = location.href !== lastEvaluatedUrl;
              if (window.__prismWebDarkEnabled) {
                const styleMissing = helper.getState() === '1' && !helper.isStyleAttached();
                const attrMissing = helper.getState() === null;
                if (styleMissing || attrMissing) {
                  scheduleHealingPass(urlChanged || cachedNativeDark === null);
                  return;
                }
                if (!urlChanged && cachedNativeDark !== null) {
                  // O(1) fast-path: dark style & attribute intact on same URL, skip forced reflow!
                  return;
                }
              } else if (!urlChanged && helper.getState() === null) {
                return;
              }
              scheduleHealingPass(urlChanged || cachedNativeDark === null);
            });
            if (document.head) {
              mo.observe(document.head, {
                childList: true,
                subtree: true,
                attributes: true,
                attributeFilter: ['content', 'media', 'rel', 'disabled']
              });
            }
            if (document.documentElement) {
              mo.observe(document.documentElement, {
                childList: true,
                attributes: true,
                attributeFilter: ['class', 'style']
              });
            }
          }
        })();
        """
    }
}

final class WeakPluginBridgeReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: WKScriptMessageHandlerWithReply?

    init(_ target: WKScriptMessageHandlerWithReply) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor (Any?, String?) -> Void
    ) {
        if let target {
            target.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
        } else {
            replyHandler(["ok": false, "offline": true], nil)
        }
    }
}

extension TabManager {
    /// `prismPage.storage` backend. The plugin comes from the content world the message was sent
    /// in, the identity from the sending tab and the origin from the frame's security origin —
    /// never from the message body.
    fileprivate func handlePluginPageStorage(message: WKScriptMessage, body: [String: Any]) -> [String: Any] {
        let worldPrefix = "prism-cs-"
        guard let worldName = message.world.name, worldName.hasPrefix(worldPrefix),
              let tab = tabs.first(where: { $0.webView === message.webView }) else {
            return ["ok": false, "error": "storage unavailable"]
        }
        let pluginId = String(worldName.dropFirst(worldPrefix.count))
        guard let plugin = (syncEngine?.sidebarPlugins ?? []).first(where: { $0.id == pluginId }),
              plugin.enabled,
              plugin.manifest.permissions.contains("prismPage") else {
            return ["ok": false, "error": "plugin not allowed"]
        }
        let sec = message.frameInfo.securityOrigin
        let scheme = sec.protocol.lowercased()
        let origin: String
        if scheme == "http" || scheme == "https", !sec.host.isEmpty {
            let defaultPort = scheme == "https" ? 443 : 80
            origin = (sec.port != 0 && sec.port != defaultPort)
                ? "\(scheme)://\(sec.host.lowercased()):\(sec.port)"
                : "\(scheme)://\(sec.host.lowercased())"
        } else {
            origin = "null"
        }
        let ns = PluginPageStorageStore.namespace(profileId: tab.profileId, isPrivate: tab.isPrivate)
        let store = PluginPageStorageStore.shared
        switch body["op"] as? String {
        case "load":
            return ["ok": true, "data": store.entries(namespace: ns, pluginId: pluginId, origin: origin)]
        case "set":
            guard let key = body["key"] as? String, let json = body["value"] as? String else {
                return ["ok": false, "error": "bad value"]
            }
            let ok = store.set(namespace: ns, pluginId: pluginId, origin: origin, key: key, json: json)
            return ok ? ["ok": true] : ["ok": false, "error": "quota exceeded"]
        case "remove":
            guard let key = body["key"] as? String else { return ["ok": false, "error": "bad key"] }
            store.set(namespace: ns, pluginId: pluginId, origin: origin, key: key, json: nil)
            return ["ok": true]
        default:
            return ["ok": false, "error": "unknown op"]
        }
    }
}

extension TabManager: WKScriptMessageHandlerWithReply {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor (Any?, String?) -> Void
    ) {
        guard message.name == "prismPluginPageBridge",
              let body = message.body as? [String: Any] else {
            replyHandler(nil, nil)
            return
        }
        if body["__execInMain"] as? Bool == true {
            guard let webView = message.webView,
                  let fnSrc = body["fnSrc"] as? String,
                  !fnSrc.isEmpty else {
                replyHandler(["ok": false, "error": "execInMain missing function or webView"], nil)
                return
            }
            let argsJson = body["argsJson"] as? String ?? "[]"
            let script = "const __fn = (\(fnSrc)); const __args = JSON.parse(argsJson); const __res = await __fn(...__args); return __res === undefined ? null : __res;"
            webView.callAsyncJavaScript(script, arguments: ["argsJson": argsJson], in: nil, in: .page) { result in
                switch result {
                case .success(let val):
                    replyHandler(["ok": true, "data": val ?? NSNull()], nil)
                case .failure(let err):
                    replyHandler(["ok": false, "error": err.localizedDescription], nil)
                }
            }
            return
        }
        if body["__storage"] as? Bool == true {
            replyHandler(handlePluginPageStorage(message: message, body: body), nil)
            return
        }
        if body["__reply"] as? Bool == true {
            let reqId = body["requestId"] as? String ?? ""
            let ok = body["ok"] as? Bool ?? true
            let data = body["data"]
            let err = body["error"] as? String
            PluginBridgeRouter.shared.resolveFromTab(requestId: reqId, ok: ok, data: data, error: err)
            replyHandler(true, nil)
            return
        }
        let pluginId = body["pluginId"] as? String ?? ""
        let channel = body["channel"] as? String ?? ""
        let payload = body["payload"]
        let tab = tabs.first(where: { $0.webView === message.webView }) ?? activeTab
        let tabId = tab?.id.uuidString ?? ""
        let profileId = tab?.profileId ?? activeProfile.id
        let url = message.webView?.url?.absoluteString ?? tab?.urlString ?? ""

        PluginBridgeRouter.shared.emitFromTab(
            tabId: tabId,
            profileId: profileId,
            url: url,
            pluginId: pluginId,
            channel: channel,
            payload: payload,
            syncEngine: syncEngine
        ) { response in
            replyHandler(response, nil)
        }
    }
}
