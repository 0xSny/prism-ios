import Foundation

enum L10n {
    private static let langKey = "prism.lang"

    static var currentSetting: AppLanguageSetting {
        get {
            guard let raw = UserDefaults.standard.string(forKey: langKey),
                  let setting = AppLanguageSetting(rawValue: raw) else {
                return .system
            }
            return setting
        }
        set {
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: langKey)
            } else {
                UserDefaults.standard.set(newValue.rawValue, forKey: langKey)
            }
        }
    }

    static var isEnglish: Bool {
        switch currentSetting {
        case .en:
            return true
        case .zhCN:
            return false
        case .system:
            return !(Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? true)
        }
    }

    static func t(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
