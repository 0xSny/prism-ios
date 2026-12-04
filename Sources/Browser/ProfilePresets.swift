import Foundation

struct ProfileTimezoneOption: Identifiable, Hashable, Sendable {
    var id: String { tz }
    let tz: String
    let countryCode: String
    let labelZh: String
    let labelEn: String
    let offset: String
    let keywords: String
}

struct ProfileLanguageOption: Identifiable, Hashable, Sendable {
    var id: String { code }
    let code: String
    let labelZh: String
    let labelEn: String
    let keywords: String
}

struct ProfileUAPreset: Identifiable, Hashable, Sendable {
    let id: String
    let labelZh: String
    let labelEn: String
    let userAgent: String
    let platform: String
}

enum ProfileFingerprintBypass {
    static let bypassHosts: Set<String> = [
        "accounts.google.com",
        "accounts.youtube.com",
        "myaccount.google.com",
        "gds.google.com",
        "consent.google.com",
        "ogs.google.com",
        "gemini.google.com",
        "aistudio.google.com",
        "bard.google.com",
        "makersuite.google.com",
    ]

    static let jsBypassCheckSnippet: String = """
    try {
      const __bh = (location.hostname || '').toLowerCase();
      if (__bh && (
        __bh === 'accounts.google.com' ||
        __bh.startsWith('accounts.google.') ||
        __bh === 'accounts.youtube.com' ||
        __bh === 'myaccount.google.com' ||
        __bh === 'gds.google.com' ||
        __bh === 'consent.google.com' ||
        __bh === 'ogs.google.com' ||
        __bh === 'gemini.google.com' ||
        __bh === 'aistudio.google.com' ||
        __bh === 'bard.google.com' ||
        __bh === 'makersuite.google.com'
      )) return;
    } catch (_) {}
    """

    static func isBypassURL(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return false
        }
        return bypassHosts.contains(host) || host.hasPrefix("accounts.google.")
    }
}

enum ProfilePresets {
    static let colorSwatches: [String] = [
        "#6366f1", // indigo
        "#06b6d4", // cyan
        "#10b981", // emerald
        "#f59e0b", // amber
        "#f43f5e", // rose
        "#a855f7", // purple
        "#ec4899", // pink
        "#3b82f6", // blue
    ]

    static let uaPresets: [ProfileUAPreset] = [
        ProfileUAPreset(
            id: "default",
            labelZh: "Mobile Safari 默认（推荐）",
            labelEn: "Mobile Safari Default (Recommended)",
            userAgent: "",
            platform: ""
        ),
        ProfileUAPreset(
            id: "ios-safari",
            labelZh: "iPhone Safari 18",
            labelEn: "iPhone Safari 18",
            userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1",
            platform: "iPhone"
        ),
        ProfileUAPreset(
            id: "mac-safari",
            labelZh: "macOS Safari 18",
            labelEn: "macOS Safari 18",
            userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15",
            platform: "MacIntel"
        ),
        ProfileUAPreset(
            id: "win-chrome",
            labelZh: "Windows Chrome 134",
            labelEn: "Windows Chrome 134",
            userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
            platform: "Win32"
        ),
        ProfileUAPreset(
            id: "mac-chrome",
            labelZh: "macOS Chrome 134",
            labelEn: "macOS Chrome 134",
            userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
            platform: "MacIntel"
        ),
    ]

    static let timezones: [ProfileTimezoneOption] = [
        ProfileTimezoneOption(tz: "Asia/Shanghai", countryCode: "CN", labelZh: "中国 · 北京 / 上海", labelEn: "China · Beijing / Shanghai", offset: "UTC+8", keywords: "cn china zhongguo beijing shanghai guangzhou shenzhen 中国 北京 上海 广州 深圳"),
        ProfileTimezoneOption(tz: "Asia/Hong_Kong", countryCode: "HK", labelZh: "中国香港", labelEn: "Hong Kong", offset: "UTC+8", keywords: "hk hongkong hong kong cn 中国 香港"),
        ProfileTimezoneOption(tz: "Asia/Macau", countryCode: "MO", labelZh: "中国澳门", labelEn: "Macau", offset: "UTC+8", keywords: "mo macau cn 中国 澳门"),
        ProfileTimezoneOption(tz: "Asia/Taipei", countryCode: "TW", labelZh: "中国台湾 · 台北", labelEn: "Taiwan · Taipei", offset: "UTC+8", keywords: "tw taiwan taipei 台湾 台北 台灣"),
        ProfileTimezoneOption(tz: "America/Los_Angeles", countryCode: "US", labelZh: "美国西部 · 洛杉矶 / 西雅图", labelEn: "US Pacific · Los Angeles / Seattle", offset: "UTC-8/-7", keywords: "us usa united states california la los angeles seattle san jose pacific 美国 美西 洛杉矶 西雅图 加州"),
        ProfileTimezoneOption(tz: "America/New_York", countryCode: "US", labelZh: "美国东部 · 纽约 / 华盛顿", labelEn: "US Eastern · New York / Washington", offset: "UTC-5/-4", keywords: "us usa united states ny new york miami washington eastern 美国 美东 纽约 华盛顿"),
        ProfileTimezoneOption(tz: "America/Chicago", countryCode: "US", labelZh: "美国中部 · 芝加哥 / 达拉斯", labelEn: "US Central · Chicago / Dallas", offset: "UTC-6/-5", keywords: "us usa united states chicago dallas texas central 美国 美中 芝加哥 达拉斯"),
        ProfileTimezoneOption(tz: "America/Denver", countryCode: "US", labelZh: "美国山地 · 丹佛 / 盐湖城", labelEn: "US Mountain · Denver", offset: "UTC-7/-6", keywords: "us usa united states denver mountain 美国 丹佛"),
        ProfileTimezoneOption(tz: "America/Phoenix", countryCode: "US", labelZh: "美国亚利桑那 · 凤凰城", labelEn: "US Arizona · Phoenix", offset: "UTC-7", keywords: "us usa united states phoenix arizona 美国 凤凰城"),
        ProfileTimezoneOption(tz: "America/Anchorage", countryCode: "US", labelZh: "美国阿拉斯加 · 安克雷奇", labelEn: "US Alaska · Anchorage", offset: "UTC-9/-8", keywords: "us usa united states alaska anchorage 美国 阿拉斯加"),
        ProfileTimezoneOption(tz: "Pacific/Honolulu", countryCode: "US", labelZh: "美国夏威夷 · 火奴鲁鲁", labelEn: "US Hawaii · Honolulu", offset: "UTC-10", keywords: "us usa united states hawaii honolulu 美国 夏威夷"),
        ProfileTimezoneOption(tz: "Asia/Tokyo", countryCode: "JP", labelZh: "日本 · 东京 / 大阪", labelEn: "Japan · Tokyo / Osaka", offset: "UTC+9", keywords: "jp japan tokyo osaka 日本 东京 大阪"),
        ProfileTimezoneOption(tz: "Asia/Seoul", countryCode: "KR", labelZh: "韩国 · 首尔", labelEn: "South Korea · Seoul", offset: "UTC+9", keywords: "kr korea seoul 韩国 首尔"),
        ProfileTimezoneOption(tz: "Asia/Singapore", countryCode: "SG", labelZh: "新加坡", labelEn: "Singapore", offset: "UTC+8", keywords: "sg singapore 新加坡"),
        ProfileTimezoneOption(tz: "Europe/London", countryCode: "GB", labelZh: "英国 · 伦敦", labelEn: "United Kingdom · London", offset: "UTC+0/+1", keywords: "gb uk united kingdom england london 英国 伦敦"),
        ProfileTimezoneOption(tz: "Europe/Berlin", countryCode: "DE", labelZh: "德国 · 柏林 / 法兰克福", labelEn: "Germany · Berlin / Frankfurt", offset: "UTC+1/+2", keywords: "de germany berlin frankfurt 德国 柏林 法兰克福"),
        ProfileTimezoneOption(tz: "Europe/Paris", countryCode: "FR", labelZh: "法国 · 巴黎", labelEn: "France · Paris", offset: "UTC+1/+2", keywords: "fr france paris 法国 巴黎"),
        ProfileTimezoneOption(tz: "Europe/Amsterdam", countryCode: "NL", labelZh: "荷兰 · 阿姆斯特丹", labelEn: "Netherlands · Amsterdam", offset: "UTC+1/+2", keywords: "nl netherlands amsterdam 荷兰 阿姆斯特丹"),
        ProfileTimezoneOption(tz: "Europe/Zurich", countryCode: "CH", labelZh: "瑞士 · 苏黎世", labelEn: "Switzerland · Zurich", offset: "UTC+1/+2", keywords: "ch switzerland zurich 瑞士 苏黎世"),
        ProfileTimezoneOption(tz: "Europe/Stockholm", countryCode: "SE", labelZh: "瑞典 · 斯德哥尔摩", labelEn: "Sweden · Stockholm", offset: "UTC+1/+2", keywords: "se sweden stockholm 瑞典 斯德哥尔摩"),
        ProfileTimezoneOption(tz: "Europe/Madrid", countryCode: "ES", labelZh: "西班牙 · 马德里", labelEn: "Spain · Madrid", offset: "UTC+1/+2", keywords: "es spain madrid 西班牙 马德里"),
        ProfileTimezoneOption(tz: "Europe/Rome", countryCode: "IT", labelZh: "意大利 · 罗马 / 米兰", labelEn: "Italy · Rome / Milan", offset: "UTC+1/+2", keywords: "it italy rome milan 意大利 罗马 米兰"),
        ProfileTimezoneOption(tz: "Europe/Moscow", countryCode: "RU", labelZh: "俄罗斯 · 莫斯科", labelEn: "Russia · Moscow", offset: "UTC+3", keywords: "ru russia moscow 俄罗斯 莫斯科"),
        ProfileTimezoneOption(tz: "Europe/Istanbul", countryCode: "TR", labelZh: "土耳其 · 伊斯坦布尔", labelEn: "Turkey · Istanbul", offset: "UTC+3", keywords: "tr turkey istanbul 土耳其 伊斯坦布尔"),
        ProfileTimezoneOption(tz: "America/Toronto", countryCode: "CA", labelZh: "加拿大东部 · 多伦多", labelEn: "Canada Eastern · Toronto", offset: "UTC-5/-4", keywords: "ca canada toronto montreal 加拿大 多伦多"),
        ProfileTimezoneOption(tz: "America/Vancouver", countryCode: "CA", labelZh: "加拿大西部 · 温哥华", labelEn: "Canada Pacific · Vancouver", offset: "UTC-8/-7", keywords: "ca canada vancouver 加拿大 温哥华"),
        ProfileTimezoneOption(tz: "Australia/Sydney", countryCode: "AU", labelZh: "澳大利亚 · 悉尼 / 墨尔本", labelEn: "Australia · Sydney / Melbourne", offset: "UTC+10/+11", keywords: "au australia sydney melbourne 澳大利亚 澳洲 悉尼 墨尔本"),
        ProfileTimezoneOption(tz: "Asia/Bangkok", countryCode: "TH", labelZh: "泰国 · 曼谷", labelEn: "Thailand · Bangkok", offset: "UTC+7", keywords: "th thailand bangkok 泰国 曼谷"),
        ProfileTimezoneOption(tz: "Asia/Ho_Chi_Minh", countryCode: "VN", labelZh: "越南 · 胡志明市", labelEn: "Vietnam · Ho Chi Minh", offset: "UTC+7", keywords: "vn vietnam hanoi ho chi minh 越南 河内 胡志明"),
        ProfileTimezoneOption(tz: "Asia/Kuala_Lumpur", countryCode: "MY", labelZh: "马来西亚 · 吉隆坡", labelEn: "Malaysia · Kuala Lumpur", offset: "UTC+8", keywords: "my malaysia kuala lumpur 马来西亚 吉隆坡"),
        ProfileTimezoneOption(tz: "Asia/Jakarta", countryCode: "ID", labelZh: "印度尼西亚 · 雅加达", labelEn: "Indonesia · Jakarta", offset: "UTC+7", keywords: "id indonesia jakarta 印尼 印度尼西亚 雅加达"),
        ProfileTimezoneOption(tz: "Asia/Manila", countryCode: "PH", labelZh: "菲律宾 · 马尼拉", labelEn: "Philippines · Manila", offset: "UTC+8", keywords: "ph philippines manila 菲律宾 马尼拉"),
        ProfileTimezoneOption(tz: "Asia/Kolkata", countryCode: "IN", labelZh: "印度 · 新德里 / 孟买", labelEn: "India · New Delhi / Mumbai", offset: "UTC+5:30", keywords: "in india delhi mumbai kolkata 印度 新德里 孟买"),
        ProfileTimezoneOption(tz: "Asia/Dubai", countryCode: "AE", labelZh: "阿联酋 · 迪拜", labelEn: "UAE · Dubai", offset: "UTC+4", keywords: "ae uae dubai 阿联酋 迪拜"),
        ProfileTimezoneOption(tz: "America/Sao_Paulo", countryCode: "BR", labelZh: "巴西 · 圣保罗", labelEn: "Brazil · Sao Paulo", offset: "UTC-3", keywords: "br brazil sao paulo 巴西 圣保罗"),
        ProfileTimezoneOption(tz: "UTC", countryCode: "UTC", labelZh: "协调世界时 (UTC)", labelEn: "Coordinated Universal Time (UTC)", offset: "UTC+0", keywords: "utc gmt greenwich 协调世界时 格林威治"),
    ]

    static let countryPrimaryTimezones: [String: String] = [
        "CN": "Asia/Shanghai",
        "TW": "Asia/Taipei",
        "HK": "Asia/Hong_Kong",
        "MO": "Asia/Macau",
        "US": "America/Los_Angeles",
        "JP": "Asia/Tokyo",
        "KR": "Asia/Seoul",
        "SG": "Asia/Singapore",
        "GB": "Europe/London",
        "UK": "Europe/London",
        "DE": "Europe/Berlin",
        "FR": "Europe/Paris",
        "NL": "Europe/Amsterdam",
        "CH": "Europe/Zurich",
        "SE": "Europe/Stockholm",
        "ES": "Europe/Madrid",
        "IT": "Europe/Rome",
        "RU": "Europe/Moscow",
        "TR": "Europe/Istanbul",
        "CA": "America/Toronto",
        "AU": "Australia/Sydney",
        "TH": "Asia/Bangkok",
        "VN": "Asia/Ho_Chi_Minh",
        "MY": "Asia/Kuala_Lumpur",
        "ID": "Asia/Jakarta",
        "PH": "Asia/Manila",
        "IN": "Asia/Kolkata",
        "AE": "Asia/Dubai",
        "BR": "America/Sao_Paulo",
        "UTC": "UTC",
    ]

    static let countryToLocale: [String: String] = [
        "US": "en-US",
        "GB": "en-GB",
        "UK": "en-GB",
        "CA": "en-CA",
        "AU": "en-AU",
        "NZ": "en-NZ",
        "IE": "en-IE",
        "SG": "en-SG",
        "IN": "en-IN",
        "PH": "en-PH",
        "MY": "en-MY",
        "ZA": "en-ZA",
        "JP": "ja-JP",
        "KR": "ko-KR",
        "HK": "zh-TW",
        "TW": "zh-TW",
        "MO": "zh-TW",
        "CN": "zh-CN",
        "DE": "de-DE",
        "AT": "de-AT",
        "CH": "de-CH",
        "FR": "fr-FR",
        "BE": "fr-BE",
        "ES": "es-ES",
        "MX": "es-MX",
        "AR": "es-AR",
        "CL": "es-CL",
        "CO": "es-CO",
        "IT": "it-IT",
        "NL": "nl-NL",
        "PT": "pt-PT",
        "BR": "pt-BR",
        "RU": "ru-RU",
        "PL": "pl-PL",
        "TR": "tr-TR",
        "ID": "id-ID",
        "TH": "th-TH",
        "VN": "vi-VN",
        "SE": "sv-SE",
        "NO": "nb-NO",
        "DK": "da-DK",
        "FI": "fi-FI",
        "IL": "he-IL",
        "AE": "ar-AE",
        "SA": "ar-SA",
        "UA": "uk-UA",
    ]

    static let languages: [ProfileLanguageOption] = [
        ProfileLanguageOption(code: "en-US", labelZh: "英语（美国）", labelEn: "English (US)", keywords: "en us english usa american 英语 英文 美国"),
        ProfileLanguageOption(code: "zh-CN", labelZh: "简体中文（中国大陆）", labelEn: "Chinese (Simplified)", keywords: "zh cn chinese simplified 简体中文 中文 中国"),
        ProfileLanguageOption(code: "zh-TW", labelZh: "繁体中文（台湾）", labelEn: "Chinese (Traditional, TW)", keywords: "zh tw taiwan traditional 繁体中文 台湾 台灣"),
        ProfileLanguageOption(code: "zh-HK", labelZh: "繁体中文（香港）", labelEn: "Chinese (Traditional, HK)", keywords: "zh hk hongkong 香港 繁体"),
        ProfileLanguageOption(code: "ja-JP", labelZh: "日语（日本）", labelEn: "Japanese", keywords: "ja jp japanese japan 日语 日本"),
        ProfileLanguageOption(code: "ko-KR", labelZh: "韩语（韩国）", labelEn: "Korean", keywords: "ko kr korean korea 韩语 韩国"),
        ProfileLanguageOption(code: "en-GB", labelZh: "英语（英国）", labelEn: "English (UK)", keywords: "en gb uk british england 英语 英国"),
        ProfileLanguageOption(code: "en-CA", labelZh: "英语（加拿大）", labelEn: "English (Canada)", keywords: "en ca canada 英语 加拿大"),
        ProfileLanguageOption(code: "en-AU", labelZh: "英语（澳大利亚）", labelEn: "English (Australia)", keywords: "en au australia 英语 澳大利亚 澳洲"),
        ProfileLanguageOption(code: "en-SG", labelZh: "英语（新加坡）", labelEn: "English (Singapore)", keywords: "en sg singapore 英语 新加坡"),
        ProfileLanguageOption(code: "de-DE", labelZh: "德语（德国）", labelEn: "German", keywords: "de german germany 德语 德国"),
        ProfileLanguageOption(code: "fr-FR", labelZh: "法语（法国）", labelEn: "French", keywords: "fr french france 法语 法国"),
        ProfileLanguageOption(code: "es-ES", labelZh: "西班牙语（西班牙）", labelEn: "Spanish (Spain)", keywords: "es spanish spain 西班牙语 西班牙"),
        ProfileLanguageOption(code: "it-IT", labelZh: "意大利语（意大利）", labelEn: "Italian", keywords: "it italian italy 意大利语 意大利"),
        ProfileLanguageOption(code: "pt-BR", labelZh: "葡萄牙语（巴西）", labelEn: "Portuguese (Brazil)", keywords: "pt br portuguese brazil 葡萄牙语 巴西"),
        ProfileLanguageOption(code: "ru-RU", labelZh: "俄语（俄罗斯）", labelEn: "Russian", keywords: "ru russian russia 俄语 俄罗斯"),
        ProfileLanguageOption(code: "nl-NL", labelZh: "荷兰语（荷兰）", labelEn: "Dutch", keywords: "nl dutch netherlands 荷兰语 荷兰"),
        ProfileLanguageOption(code: "th-TH", labelZh: "泰语（泰国）", labelEn: "Thai", keywords: "th thai thailand 泰语 泰国"),
        ProfileLanguageOption(code: "vi-VN", labelZh: "越南语（越南）", labelEn: "Vietnamese", keywords: "vi vn vietnamese vietnam 越南语 越南"),
        ProfileLanguageOption(code: "id-ID", labelZh: "印尼语（印度尼西亚）", labelEn: "Indonesian", keywords: "id indonesian indonesia 印尼语 印度尼西亚"),
        ProfileLanguageOption(code: "ar-AE", labelZh: "阿拉伯语（阿联酋）", labelEn: "Arabic (UAE)", keywords: "ar ae arabic uae dubai 阿拉伯语 阿联酋 迪拜"),
    ]

    static func filterTimezones(_ query: String) -> [ProfileTimezoneOption] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return timezones
        }
        let curated = timezones.filter { opt in
            opt.tz.lowercased().contains(q)
                || opt.countryCode.lowercased() == q
                || opt.labelZh.lowercased().contains(q)
                || opt.labelEn.lowercased().contains(q)
                || opt.offset.lowercased().contains(q)
                || opt.keywords.lowercased().contains(q)
        }
        let curatedIds = Set(curated.map(\.tz))
        var extra: [ProfileTimezoneOption] = []
        for ident in TimeZone.knownTimeZoneIdentifiers where !curatedIds.contains(ident) {
            if ident.lowercased().contains(q) {
                let sec = TimeZone(identifier: ident)?.secondsFromGMT() ?? 0
                let hours = sec / 3600
                let mins = abs((sec % 3600) / 60)
                let sign = sec >= 0 ? "+" : "-"
                let offsetText = mins > 0
                    ? String(format: "UTC%@%d:%02d", sign, abs(hours), mins)
                    : String(format: "UTC%@%d", sign, abs(hours))
                let city = ident.split(separator: "/").last.map { String($0).replacingOccurrences(of: "_", with: " ") } ?? ident
                extra.append(ProfileTimezoneOption(
                    tz: ident,
                    countryCode: "IANA",
                    labelZh: city,
                    labelEn: city,
                    offset: offsetText,
                    keywords: ident
                ))
                if extra.count >= 20 { break }
            }
        }
        return curated + extra
    }

    static func findTimezoneOption(_ raw: String) -> ProfileTimezoneOption? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        return timezones.first { $0.tz.lowercased() == q }
    }

    static func normalizeTimezoneInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if TimeZone(identifier: trimmed) != nil {
            return trimmed
        }
        let upper = trimmed.uppercased()
        if let mapped = countryPrimaryTimezones[upper], TimeZone(identifier: mapped) != nil {
            return mapped
        }
        let matches = filterTimezones(trimmed)
        if matches.count == 1 {
            return matches[0].tz
        }
        return trimmed
    }

    static func filterLanguages(_ query: String) -> [ProfileLanguageOption] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return languages
        }
        return languages.filter { opt in
            opt.code.lowercased().contains(q)
                || opt.labelZh.lowercased().contains(q)
                || opt.labelEn.lowercased().contains(q)
                || opt.keywords.lowercased().contains(q)
        }
    }

    static func formatAcceptLanguage(_ lang: String) -> String {
        let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let dashIdx = trimmed.firstIndex(of: "-") {
            let base = String(trimmed[..<dashIdx])
            if !base.isEmpty && base != trimmed {
                return "\(trimmed),\(base);q=0.9"
            }
        }
        return trimmed
    }

    static func mapCountryToLocale(_ countryCode: String?) -> String? {
        guard let countryCode else { return nil }
        let cc = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cc.isEmpty else { return nil }
        if let mapped = countryToLocale[cc] {
            return mapped
        }
        if cc.count == 2 && cc.allSatisfy({ $0 >= "A" && $0 <= "Z" }) {
            return "en-US"
        }
        return nil
    }
}
