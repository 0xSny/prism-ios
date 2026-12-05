import SwiftUI

struct ProfileEditorView: View {
    @ObservedObject var syncEngine: SyncEngine
    @ObservedObject var tabManager: TabManager
    let existingProfile: BrowserProfile?
    var onSaved: ((BrowserProfile) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var color: String
    @State private var proxyMode: ProxyMode
    @State private var proxyRules: String
    @State private var spoofingEnabled: Bool
    @State private var autoAlignProxyGeo: Bool
    @State private var language: String
    @State private var timezone: String
    @State private var userAgent: String
    @State private var platform: String
    @State private var canvasNoise: Bool
    @State private var blockTrackers: Bool
    @State private var fingerprintSeed: UInt32
    @State private var resolvedGeo: ProxyGeoAlignment?

    @State private var isProbingGeo = false
    @State private var probeResult: ProxyGeoAlignment?
    @State private var cookieTotal: Int?
    @State private var cookieTopDomains: [(domain: String, count: Int)] = []
    @State private var loadingCookies = false
    @State private var showClearConfirm = false
    @State private var showDeleteConfirm = false

    init(
        syncEngine: SyncEngine,
        tabManager: TabManager,
        existingProfile: BrowserProfile?,
        onSaved: ((BrowserProfile) -> Void)? = nil
    ) {
        self.syncEngine = syncEngine
        self.tabManager = tabManager
        self.existingProfile = existingProfile
        self.onSaved = onSaved

        let fp = existingProfile?.fingerprint ?? FingerprintConfig(
            spoofingEnabled: false,
            canvasNoise: true,
            blockTrackers: true,
            autoAlignProxyGeo: true
        )
        let effectiveSpoof: Bool = {
            if let existing = existingProfile {
                return ProfileDataStoreRegistry.shared.effectiveSpoofingEnabled(for: existing)
            }
            return false
        }()
        let initialSeed = fp.fingerprintSeed ?? ProfileDataStoreRegistry.generateRandomSeed()

        _name = State(initialValue: existingProfile?.name ?? "")
        _color = State(initialValue: existingProfile?.color ?? (ProfilePresets.colorSwatches.first ?? "#6366f1"))
        _proxyMode = State(initialValue: existingProfile?.proxyMode ?? .system)
        _proxyRules = State(initialValue: existingProfile?.proxyRules ?? "")
        _spoofingEnabled = State(initialValue: effectiveSpoof)
        _autoAlignProxyGeo = State(initialValue: fp.autoAlignProxyGeo ?? true)
        _language = State(initialValue: fp.language ?? "")
        _timezone = State(initialValue: fp.timezone ?? "")
        _userAgent = State(initialValue: fp.userAgent ?? "")
        _platform = State(initialValue: fp.platform ?? "")
        _canvasNoise = State(initialValue: fp.canvasNoise)
        _blockTrackers = State(initialValue: fp.blockTrackers)
        _fingerprintSeed = State(initialValue: initialSeed)
        _resolvedGeo = State(initialValue: fp.resolvedGeo)
    }

    private var isEditMode: Bool { existingProfile != nil }
    private var isDefaultProfile: Bool { existingProfile?.id == "default" }

    var body: some View {
        NavigationStack {
            Form {
                basicSection
                proxySection
                fingerprintSection
                if isEditMode {
                    storageSection
                }
            }
            .navigationTitle(isEditMode ? L10n.t("编辑隔离身份", "Edit Profile") : L10n.t("新建隔离身份", "New Profile"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("保存", "Save")) {
                        saveProfile()
                    }
                    .fontWeight(.semibold)
                }
            }
            .task {
                if let prof = existingProfile {
                    await loadCookieSummary(for: prof)
                }
            }
            .alert(L10n.t("清除此身份数据？", "Clear Profile Data?"), isPresented: $showClearConfirm) {
                Button(L10n.t("取消", "Cancel"), role: .cancel) {}
                Button(L10n.t("清除 Cookie 与缓存", "Clear Cookies & Cache"), role: .destructive) {
                    guard let prof = existingProfile else { return }
                    Task {
                        await tabManager.clearWebsiteData(for: prof)
                        await loadCookieSummary(for: prof)
                    }
                }
            } message: {
                Text(L10n.t("将清空该身份独立的 Cookie、LocalStorage 和网页缓存，不会影响其他身份。", "This clears cookies, LocalStorage, and cache only for this profile."))
            }
            .alert(L10n.t("删除此隔离身份？", "Delete Profile?"), isPresented: $showDeleteConfirm) {
                Button(L10n.t("取消", "Cancel"), role: .cancel) {}
                Button(L10n.t("删除", "Delete"), role: .destructive) {
                    guard let prof = existingProfile, prof.id != "default" else { return }
                    syncEngine.deleteProfile(id: prof.id)
                    Task {
                        await ProfileDataStoreRegistry.shared.removeDataStore(for: prof.id)
                    }
                    tabManager.showToast(L10n.t("已删除身份 \"\(prof.name)\"", "Deleted profile \"\(prof.name)\""))
                    dismiss()
                }
            } message: {
                Text(L10n.t("删除后将同步移除该身份配置，使用此身份的标签页将自动切回默认身份。", "Deleting this profile removes its config across devices and switches its tabs back to Default."))
            }
        }
    }

    // MARK: - Form Sections

    @ViewBuilder
    private var basicSection: some View {
        Section(L10n.t("基础信息", "Basic Info")) {
            TextField(L10n.t("身份名称（如：美区研究、工作）", "Profile Name (e.g. US Research, Work)"), text: $name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)

            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("身份标识色", "Badge Color"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    ForEach(ProfilePresets.colorSwatches, id: \.self) { swatch in
                        let selected = color.lowercased() == swatch.lowercased()
                        Button {
                            color = swatch
                        } label: {
                            Circle()
                                .fill(Color(hex: swatch) ?? .indigo)
                                .frame(width: 26, height: 26)
                                .overlay {
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .overlay(
                                    Circle()
                                        .stroke(Color.primary.opacity(selected ? 0.55 : 0.08), lineWidth: selected ? 2 : 1)
                                        .padding(-2)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var proxySection: some View {
        Section {
            Picker(L10n.t("网络代理模式", "Proxy Mode"), selection: $proxyMode) {
                Text(L10n.t("系统代理", "System")).tag(ProxyMode.system)
                Text(L10n.t("直连", "Direct")).tag(ProxyMode.direct)
                Text(L10n.t("自定义", "Custom")).tag(ProxyMode.custom)
            }
            .pickerStyle(.segmented)

            if proxyMode == .custom {
                TextField("socks5://127.0.0.1:7891", text: $proxyRules)
                    .font(.system(.subheadline, design: .monospaced))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Text(L10n.t(
                    "支持 socks5://、http:// 及带账号密码格式（如 socks5://user:pass@host:port）。",
                    "Supports socks5://, http://, and user:pass@host:port credentials."
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Button {
                Task { await runGeoProbe(applyToManualFields: false) }
            } label: {
                HStack {
                    if isProbingGeo {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "globe.asia.australia")
                            .foregroundStyle(.cyan)
                    }
                    Text(isProbingGeo
                        ? L10n.t("正在探测出口 IP 与地理信息...", "Probing exit IP & location...")
                        : L10n.t("检测当前代理出口 IP", "Check Exit IP & Region"))
                }
            }
            .disabled(isProbingGeo)

            if let geo = probeResult ?? resolvedGeo, geo.status != "idle" {
                geoStatusCard(geo)
            }
        } header: {
            Text(L10n.t("网络代理", "Network Proxy"))
        }
    }

    @ViewBuilder
    private var fingerprintSection: some View {
        Section {
            Toggle(L10n.t("开启反检测指纹伪装", "Anti-Detect Fingerprint Spoofing"), isOn: $spoofingEnabled)

            if !spoofingEnabled {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    Text(L10n.t(
                        "纯净模式：零脚本注入，保持原生 Mobile Safari 特征，避免高风控站点误判。",
                        "Pure Mode: Zero script injection, keeping native Mobile Safari characteristics."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else {
                Toggle(L10n.t("跟随代理 IP 自动对齐时区与语言", "Auto-Align Timezone & Language to Proxy IP"), isOn: $autoAlignProxyGeo)

                Button {
                    Task { await runGeoProbe(applyToManualFields: true) }
                } label: {
                    HStack {
                        if isProbingGeo {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "location.viewfinder")
                                .foregroundStyle(Color.emeraldFallback)
                        }
                        Text(L10n.t("立即按代理 IP 对齐时区与语言", "Align Now from Proxy Exit IP"))
                    }
                }
                .disabled(isProbingGeo)

                NavigationLink {
                    LanguagePickerView(selection: $language)
                } label: {
                    HStack {
                        Text(L10n.t("网页语言 (Accept-Language)", "Web Language"))
                        Spacer()
                        Text(languageSummaryText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                NavigationLink {
                    TimezonePickerView(selection: $timezone)
                } label: {
                    HStack {
                        Text(L10n.t("浏览器时区 (Timezone)", "Browser Timezone"))
                        Spacer()
                        Text(timezoneSummaryText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Picker(L10n.t("User-Agent 预设", "User-Agent Preset"), selection: uaPresetBinding) {
                    ForEach(ProfilePresets.uaPresets) { preset in
                        Text(L10n.t(preset.labelZh, preset.labelEn)).tag(preset.id)
                    }
                    if !ProfilePresets.uaPresets.contains(where: { $0.userAgent == userAgent }) {
                        Text(L10n.t("自定义 UA", "Custom UA")).tag("custom")
                    }
                }

                TextField(L10n.t("自定义 User-Agent（留空为默认 Safari）", "Custom User-Agent (optional)"), text: $userAgent)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)

                TextField(L10n.t("navigator.platform（留空保持默认）", "navigator.platform (optional)"), text: $platform)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)

                Toggle(L10n.t("Canvas 确定性微噪点", "Canvas Deterministic Noise"), isOn: $canvasNoise)
                Toggle(L10n.t("屏蔽追踪器与强跳拦截", "Block Trackers & Rogue App Jumps"), isOn: $blockTrackers)

                HStack {
                    Label(L10n.t("指纹种子", "Fingerprint Seed"), systemImage: "cpu")
                    Spacer()
                    Text(String(format: "#%08X", fingerprintSeed))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button(L10n.t("重随", "Randomize")) {
                        fingerprintSeed = ProfileDataStoreRegistry.generateRandomSeed()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } header: {
            Text(L10n.t("指纹、时区与语言", "Fingerprint, Timezone & Language"))
        } footer: {
            if spoofingEnabled {
                Text(L10n.t(
                    "已覆盖 JS 层 navigator.language/languages、Intl.DateTimeFormat、Date 时区、Geolocation 及主文档 Accept-Language 请求头；受 iOS WKWebView 沙盒限制，图片/XHR 等子资源请求头仍由系统底层发送，且 Google 登录与 Gemini 域名会自动保持纯净模式。",
                    "Spoofs JS navigator.language/languages, Intl.DateTimeFormat, Date timezone, Geolocation, and main-frame Accept-Language. Due to iOS WKWebView limits, subresource headers remain system-managed, and Google Auth / Gemini stay in Pure Mode."
                ))
            }
        }
    }

    @ViewBuilder
    private var storageSection: some View {
        Section(L10n.t("数据与容器", "Storage & Container")) {
            HStack {
                Text(L10n.t("已存储 Cookie", "Stored Cookies"))
                Spacer()
                if loadingCookies {
                    ProgressView().controlSize(.small)
                } else {
                    Text("\(cookieTotal ?? 0)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if !cookieTopDomains.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(cookieTopDomains.prefix(5), id: \.domain) { item in
                        HStack {
                            Text(item.domain)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(item.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label(L10n.t("清除此身份的 Cookie 与缓存", "Clear Cookies & Cache"), systemImage: "eraser")
            }

            if !isDefaultProfile {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label(L10n.t("删除此隔离身份", "Delete This Profile"), systemImage: "trash")
                }
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func geoStatusCard(_ geo: ProxyGeoAlignment) -> some View {
        if geo.status == "aligned" {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(geo.ip ?? "")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                    Spacer()
                    if let cc = geo.countryCode, !cc.isEmpty {
                        Text(cc)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15), in: Capsule())
                    }
                }
                let locParts = [geo.city, geo.timezone, geo.language].compactMap { $0 }.filter { !$0.isEmpty }
                if !locParts.isEmpty {
                    Text(locParts.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } else if geo.status == "failed" {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(geo.error ?? L10n.t("出口 IP 探测失败", "Exit IP probe failed"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var uaPresetBinding: Binding<String> {
        Binding(
            get: {
                ProfilePresets.uaPresets.first(where: { $0.userAgent == userAgent })?.id ?? "custom"
            },
            set: { newId in
                guard let preset = ProfilePresets.uaPresets.first(where: { $0.id == newId }) else { return }
                userAgent = preset.userAgent
                platform = preset.platform
            }
        )
    }

    private var languageSummaryText: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let opt = ProfilePresets.languages.first(where: { $0.code.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return "\(opt.code) · \(L10n.t(opt.labelZh, opt.labelEn))"
            }
            return trimmed
        }
        if autoAlignProxyGeo, let geoLang = (probeResult ?? resolvedGeo)?.language, !geoLang.isEmpty {
            return L10n.t("自动 (\(geoLang))", "Auto (\(geoLang))")
        }
        return L10n.t("自动（跟随代理 IP）", "Auto (Proxy IP)")
    }

    private var timezoneSummaryText: String {
        let trimmed = timezone.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let opt = ProfilePresets.findTimezoneOption(trimmed) {
                return "\(opt.countryCode) · \(L10n.t(opt.labelZh, opt.labelEn))"
            }
            return trimmed
        }
        if autoAlignProxyGeo, let geoTz = (probeResult ?? resolvedGeo)?.timezone, !geoTz.isEmpty {
            return L10n.t("自动 (\(geoTz))", "Auto (\(geoTz))")
        }
        return L10n.t("自动（跟随代理 IP）", "Auto (Proxy IP)")
    }

    private func buildDraftProfile() -> BrowserProfile {
        let pid = existingProfile?.id ?? UUID().uuidString.lowercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? (existingProfile?.name ?? "Profile") : cleanName
        let cleanProxy = proxyMode == .custom ? proxyRules.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let cleanLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTz = ProfilePresets.normalizeTimezoneInput(timezone) ?? ""
        let cleanUA = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines)

        let fp = FingerprintConfig(
            spoofingEnabled: spoofingEnabled,
            userAgent: cleanUA.isEmpty ? nil : cleanUA,
            platform: cleanPlatform.isEmpty ? nil : cleanPlatform,
            language: cleanLang.isEmpty ? nil : cleanLang,
            timezone: cleanTz.isEmpty ? nil : cleanTz,
            hardwareConcurrency: existingProfile?.fingerprint.hardwareConcurrency,
            deviceMemory: existingProfile?.fingerprint.deviceMemory,
            canvasNoise: canvasNoise,
            webglVendor: existingProfile?.fingerprint.webglVendor,
            webglRenderer: existingProfile?.fingerprint.webglRenderer,
            blockTrackers: blockTrackers,
            fingerprintSeed: fingerprintSeed,
            osPreset: existingProfile?.fingerprint.osPreset,
            autoAlignProxyGeo: autoAlignProxyGeo,
            resolvedGeo: probeResult ?? resolvedGeo
        )

        return BrowserProfile(
            id: pid,
            name: finalName,
            color: color,
            partition: existingProfile?.partition ?? "persist:prism-\(pid)",
            proxyMode: proxyMode,
            proxyRules: cleanProxy,
            fingerprint: fp,
            createdAt: existingProfile?.createdAt ?? (Date().timeIntervalSince1970 * 1000)
        )
    }

    private func runGeoProbe(applyToManualFields: Bool) async {
        isProbingGeo = true
        defer { isProbingGeo = false }
        let draft = buildDraftProfile()
        let result = await ProfileDataStoreRegistry.shared.probeExitGeo(for: draft)
        probeResult = result
        if result.status == "aligned" {
            resolvedGeo = result
            if applyToManualFields {
                if autoAlignProxyGeo {
                    timezone = ""
                    language = ""
                } else {
                    if let tz = result.timezone, !tz.isEmpty {
                        timezone = tz
                    }
                    if let lang = result.language, !lang.isEmpty {
                        language = lang
                    }
                }
                tabManager.showToast(L10n.t(
                    "已对齐代理出口：\(result.timezone ?? "") · \(result.language ?? "")",
                    "Aligned to exit IP: \(result.timezone ?? "") · \(result.language ?? "")"
                ))
            }
        }
    }

    private func loadCookieSummary(for profile: BrowserProfile) async {
        loadingCookies = true
        let summary = await ProfileDataStoreRegistry.shared.cookieSummary(for: profile)
        cookieTotal = summary.total
        cookieTopDomains = summary.domains
        loadingCookies = false
    }

    private func saveProfile() {
        let updated = buildDraftProfile()
        syncEngine.upsertProfile(updated)
        if !isEditMode {
            tabManager.switchProfileForActiveTab(updated.id)
        } else {
            tabManager.applyProfileChanges(profileId: updated.id, reloadLiveTabs: true)
        }
        tabManager.showToast(
            isEditMode
                ? L10n.t("已更新身份 \"\(updated.name)\"", "Updated profile \"\(updated.name)\"")
                : L10n.t("已创建身份 \"\(updated.name)\"", "Created profile \"\(updated.name)\"")
        )
        onSaved?(updated)
        dismiss()
    }
}

private extension Color {
    static let emeraldFallback = Color(red: 0.06, green: 0.72, blue: 0.51)
}

// MARK: - Searchable Timezone Picker

struct TimezonePickerView: View {
    @Binding var selection: String
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var filteredOptions: [ProfileTimezoneOption] {
        ProfilePresets.filterTimezones(query)
    }

    private var customValidIdentifier: String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              TimeZone(identifier: trimmed) != nil,
              !filteredOptions.contains(where: { $0.tz.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return nil
        }
        return trimmed
    }

    var body: some View {
        List {
            Section {
                Button {
                    selection = ""
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t("🌐 跟随代理 IP 自动对齐（推荐）", "🌐 Auto-Align with Proxy IP (Recommended)"))
                                .foregroundStyle(.primary)
                            Text(L10n.t("留空时将自动使用代理出口所在地区时区", "Automatically uses proxy exit region timezone"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.blue)
                        }
                    }
                }
            }

            if let customTz = customValidIdentifier {
                Section(L10n.t("使用输入的 IANA 时区", "Use Entered IANA Timezone")) {
                    Button {
                        selection = customTz
                        dismiss()
                    } label: {
                        HStack {
                            Text(customTz)
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.primary)
                            Spacer()
                            if selection == customTz {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }

            Section(L10n.t("常用时区 (\(filteredOptions.count))", "Timezones (\(filteredOptions.count))")) {
                ForEach(filteredOptions) { opt in
                    Button {
                        selection = opt.tz
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Text(opt.countryCode)
                                .font(.caption2.monospaced().weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 5))
                                .foregroundStyle(.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.t(opt.labelZh, opt.labelEn))
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Text("\(opt.tz) · \(opt.offset)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selection.caseInsensitiveCompare(opt.tz) == .orderedSame {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L10n.t("搜索 CN / US / JP / 东京 / America/New_York", "Search CN / US / JP / Tokyo / IANA")
        )
        .navigationTitle(L10n.t("选择时区", "Select Timezone"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Searchable Language Picker

struct LanguagePickerView: View {
    @Binding var selection: String
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var filteredOptions: [ProfileLanguageOption] {
        ProfilePresets.filterLanguages(query)
    }

    private var customLocaleCandidate: String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !filteredOptions.contains(where: { $0.code.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return nil
        }
        return trimmed
    }

    var body: some View {
        List {
            Section {
                Button {
                    selection = ""
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t("🌐 跟随代理 IP 自动对齐（推荐）", "🌐 Auto-Align with Proxy IP (Recommended)"))
                                .foregroundStyle(.primary)
                            Text(L10n.t("留空时自动匹配代理出口国家对应的首选语言", "Automatically matches proxy exit country language"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.blue)
                        }
                    }
                }
            }

            if let customCode = customLocaleCandidate {
                Section(L10n.t("使用自定义语言代码", "Use Custom Locale Tag")) {
                    Button {
                        selection = customCode
                        dismiss()
                    } label: {
                        HStack {
                            Text(customCode)
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.primary)
                            Spacer()
                            if selection == customCode {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }

            Section(L10n.t("常用语言 (\(filteredOptions.count))", "Languages (\(filteredOptions.count))")) {
                ForEach(filteredOptions) { opt in
                    Button {
                        selection = opt.code
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.t(opt.labelZh, opt.labelEn))
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Text(opt.code)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selection.caseInsensitiveCompare(opt.code) == .orderedSame {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L10n.t("搜索 en-US / zh-TW / 日语 / ja-JP", "Search en-US / zh-TW / Japanese")
        )
        .navigationTitle(L10n.t("选择网页语言", "Select Web Language"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
