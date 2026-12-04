import SwiftUI

struct LoadErrorOverlayView: View {
    let error: TabLoadError
    let profile: BrowserProfile
    let canGoBack: Bool
    let onRetry: () -> Void
    let onEditProfile: () -> Void
    let onSwitchSystemProxy: () -> Void
    let onGoBack: () -> Void

    @State private var isProbingGeo = false
    @State private var probeResult: ProxyGeoAlignment?
    @State private var showErrorDetails = false

    private var iconName: String {
        switch error.category {
        case .offline: return "wifi.slash"
        case .proxy: return "network.slash"
        case .dns: return "magnifyingglass.circle"
        case .timeout: return "clock.badge.exclamationmark"
        case .ssl: return "lock.trianglebadge.exclamationmark"
        case .refused: return "xmark.shield"
        case .generic: return "exclamationmark.triangle"
        }
    }

    private var tintColor: Color {
        switch error.category {
        case .offline, .timeout: return .orange
        case .proxy: return .cyan
        case .ssl, .refused: return .red
        case .dns: return .indigo
        case .generic: return .blue
        }
    }

    private var headlineText: String {
        switch error.category {
        case .offline:
            return L10n.t("似乎已断开网络连接", "You Appear to Be Offline")
        case .proxy:
            return L10n.t("自定义代理连接失败", "Custom Proxy Connection Failed")
        case .dns:
            return L10n.t("找不到此服务器 (DNS 解析失败)", "Server Not Found (DNS Error)")
        case .timeout:
            return L10n.t("连接服务器超时", "Connection Timed Out")
        case .ssl:
            return L10n.t("安全连接 (SSL/TLS) 异常", "Secure Connection Failed")
        case .refused:
            return L10n.t("目标服务器拒绝连接", "Connection Refused")
        case .generic:
            return L10n.t("无法打开此网页", "Cannot Open Page")
        }
    }

    private var suggestionText: String {
        switch error.category {
        case .offline:
            return L10n.t("请检查 Wi-Fi 或蜂窝网络是否已连接，然后重试。", "Check your Wi-Fi or cellular connection and try again.")
        case .proxy:
            return L10n.t("当前身份正在使用自定义代理，请确认代理节点已启动且端口/密码正确，或临时切回系统代理。", "This profile uses a custom proxy. Verify the proxy server is running or switch back to System Proxy.")
        case .dns:
            return L10n.t("无法解析域名 \(error.host)，请检查网址拼写或尝试切换代理节点。", "Could not resolve \(error.host). Check the URL or switch proxy nodes.")
        case .timeout:
            return L10n.t("目标站点或代理响应过慢，可检测当前出口 IP 连通性或稍后重试。", "The server or proxy took too long to respond. Probe exit IP or retry.")
        case .ssl:
            return L10n.t("服务器证书不受信任或系统时间异常，请确认当前网络未被劫持。", "The SSL certificate could not be verified for this connection.")
        case .refused:
            return L10n.t("目标端口未响应请求，请稍后重试或检查代理设置。", "The host refused the connection. Retry or inspect your proxy settings.")
        case .generic:
            return error.message
        }
    }

    private var proxyLabel: String {
        switch error.proxyMode {
        case .system: return L10n.t("系统代理", "System Proxy")
        case .direct: return L10n.t("直连", "Direct")
        case .custom:
            return error.proxyRules.isEmpty
                ? L10n.t("自定义代理", "Custom Proxy")
                : error.proxyRules
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Spacer(minLength: 36)

                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(tintColor.opacity(0.14))
                            .frame(width: 64, height: 64)
                        Image(systemName: iconName)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(tintColor)
                    }

                    Text(headlineText)
                        .font(.title3.weight(.bold))
                        .multilineTextAlignment(.center)

                    Text(suggestionText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)

                    Text(error.urlString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))

                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(profile.swiftColor)
                                .frame(width: 8, height: 8)
                            Text(profile.name)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())

                        Text(proxyLabel)
                            .font(.caption.monospaced())
                            .foregroundStyle(error.proxyMode == .custom ? .cyan : .secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }

                    if let probe = probeResult {
                        HStack(spacing: 8) {
                            Image(systemName: probe.status == "aligned" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(probe.status == "aligned" ? .green : .orange)
                            if probe.status == "aligned" {
                                Text("\(probe.ip ?? "") · \([probe.countryCode, probe.city].compactMap { $0 }.joined(separator: " "))")
                                    .font(.caption.monospaced())
                            } else {
                                Text(probe.error ?? L10n.t("出口探测失败", "Probe failed"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(10)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showErrorDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showErrorDetails ? L10n.t("隐藏错误详情", "Hide Details") : L10n.t("查看错误详情", "Error Details"))
                            Image(systemName: showErrorDetails ? "chevron.up" : "chevron.down")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if showErrorDetails {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(error.errorDomain) (\(error.errorCode))")
                                .font(.caption2.monospaced().weight(.semibold))
                            Text(error.message)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    }

                    VStack(spacing: 10) {
                        Button(action: onRetry) {
                            Label(L10n.t("重新加载", "Reload"), systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if error.proxyMode == .custom {
                            Button(action: onSwitchSystemProxy) {
                                Label(L10n.t("切为系统代理并重试", "Switch to System Proxy & Retry"), systemImage: "arrow.triangle.2.circlepath")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        HStack(spacing: 10) {
                            Button(action: onEditProfile) {
                                Label(L10n.t("代理与身份", "Proxy & Profile"), systemImage: "slider.horizontal.3")
                                    .font(.caption.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                Task {
                                    isProbingGeo = true
                                    probeResult = await ProfileDataStoreRegistry.shared.probeExitGeo(for: profile)
                                    isProbingGeo = false
                                }
                            } label: {
                                if isProbingGeo {
                                    ProgressView()
                                        .controlSize(.small)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 9)
                                } else {
                                    Label(L10n.t("测出口 IP", "Probe IP"), systemImage: "globe")
                                        .font(.caption.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 9)
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isProbingGeo)
                        }

                        if canGoBack {
                            Button(action: onGoBack) {
                                Label(L10n.t("返回上一页", "Go Back"), systemImage: "chevron.left")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(22)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.08), radius: 18, y: 6)
                .padding(.horizontal, 18)

                Spacer(minLength: 90)
            }
        }
        .background(Color(.systemGroupedBackground))
    }
}
