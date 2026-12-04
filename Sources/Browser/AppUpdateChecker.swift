import Foundation

@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()
    static let repoURLString = "https://prism.zzaoo.com/ios/repo.json"

    @Published var latestVersion: String?
    @Published var latestBuildVersion: String?
    @Published var downloadURL: URL?
    @Published var releaseNotes: String?
    @Published var hasUpdate: Bool = false
    @Published var isChecking: Bool = false
    @Published var lastCheckedAt: Date?
    @Published var lastCheckError: String?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.2"
    }

    var currentBuildVersion: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1202"
    }

    func checkForUpdates(manual: Bool = false) async {
        guard !isChecking else { return }
        guard let url = URL(string: Self.repoURLString) else { return }
        isChecking = true
        if manual {
            lastCheckError = nil
        }
        defer {
            isChecking = false
            lastCheckedAt = Date()
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("Prism-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let apps = json["apps"] as? [[String: Any]],
                  let firstApp = apps.first,
                  let versions = firstApp["versions"] as? [[String: Any]],
                  let latest = versions.first,
                  let remoteVer = (latest["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !remoteVer.isEmpty else {
                if manual {
                    lastCheckError = L10n.t("无法解析软件源信息", "Failed to parse repo metadata")
                }
                return
            }

            let remoteBuild = (latest["buildVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawDownload = (latest["downloadURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = (latest["localizedDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            self.latestVersion = remoteVer
            self.latestBuildVersion = remoteBuild
            self.downloadURL = rawDownload.flatMap { URL(string: $0) }
            self.releaseNotes = notes

            let cmp = Self.compareVersionStrings(remoteVer, currentVersion)
            if cmp > 0 {
                self.hasUpdate = true
            } else if cmp == 0,
                      let rb = remoteBuild.flatMap({ Int($0) }),
                      let cb = Int(currentBuildVersion),
                      rb > cb {
                self.hasUpdate = true
            } else {
                self.hasUpdate = false
            }
            self.lastCheckError = nil
        } catch {
            if manual {
                self.lastCheckError = error.localizedDescription
            }
        }
    }

    nonisolated static func compareVersionStrings(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }
}
