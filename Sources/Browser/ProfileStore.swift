import CryptoKit
import Foundation
import Network
import WebKit

@MainActor
final class ProfileDataStoreRegistry {
    static let shared = ProfileDataStoreRegistry()
    private var cache: [String: WKWebsiteDataStore] = [:]
    private var privateDataStore: WKWebsiteDataStore?
    private var cachedFpScripts: [String: (sig: String, script: WKUserScript)] = [:]

    func dataStore(for profile: BrowserProfile, isPrivate: Bool) -> WKWebsiteDataStore {
        if isPrivate {
            let store = privateDataStore ?? WKWebsiteDataStore.nonPersistent()
            privateDataStore = store
            applyProxy(for: profile, to: store)
            return store
        }
        return dataStore(for: profile)
    }

    func resetPrivateDataStore() async {
        guard let store = privateDataStore else { return }
        privateDataStore = nil
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    func dataStore(for profile: BrowserProfile) -> WKWebsiteDataStore {
        if profile.id == "default" {
            let store = WKWebsiteDataStore.default()
            applyProxy(for: profile, to: store)
            return store
        }
        if let existing = cache[profile.id] {
            applyProxy(for: profile, to: existing)
            return existing
        }
        let uuid = deterministicUUID(for: profile.id)
        let store = WKWebsiteDataStore(forIdentifier: uuid)
        applyProxy(for: profile, to: store)
        cache[profile.id] = store
        return store
    }

    func applyProxy(for profile: BrowserProfile, to store: WKWebsiteDataStore) {
        guard profile.proxyMode == .custom,
              let config = Self.buildProxyConfiguration(from: profile.proxyRules) else {
            store.proxyConfigurations = []
            return
        }
        store.proxyConfigurations = [config]
    }

    nonisolated static func buildProxyConfiguration(from rawInput: String) -> ProxyConfiguration? {
        let raw = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        // Parse scheme/rule prefix like http=host:port;https=... or socks5://user:pass@host:port
        var candidate = (raw.components(separatedBy: ";").first ?? raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var isSocks = false
        if let eqIdx = candidate.firstIndex(of: "=") {
            let prefix = candidate[..<eqIdx].lowercased()
            if prefix.contains("socks") {
                isSocks = true
            }
            candidate = String(candidate[candidate.index(after: eqIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = candidate.lowercased()
        if lower.hasPrefix("socks5://") || lower.hasPrefix("socks5h://") || lower.hasPrefix("socks://") {
            isSocks = true
        }

        let normalizedURLString: String = {
            if lower.hasPrefix("socks5h://") {
                return "socks5://" + String(candidate.dropFirst("socks5h://".count))
            }
            return candidate.contains("://") ? candidate : "http://\(candidate)"
        }()

        guard let components = URLComponents(string: normalizedURLString),
              let host = components.host, !host.isEmpty,
              let portInt = components.port,
              let portNum = UInt16(exactly: portInt),
              let port = NWEndpoint.Port(rawValue: portNum) else {
            return nil
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        var config = isSocks
            ? ProxyConfiguration(socksv5Proxy: endpoint)
            : ProxyConfiguration(httpCONNECTProxy: endpoint)
        if let user = components.user, !user.isEmpty {
            config.applyCredential(username: user, password: components.password ?? "")
        }
        return config
    }

    // MARK: - Persona Resolution

    func proxySignature(for profile: BrowserProfile) -> String {
        let mode = (profile.proxyMode ?? .system).rawValue
        let rules = profile.proxyMode == .custom ? profile.proxyRules.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return "\(mode)|\(rules)"
    }

    func effectiveSpoofingEnabled(for profile: BrowserProfile) -> Bool {
        if let explicit = profile.fingerprint.spoofingEnabled {
            return explicit
        }
        let hasLang = !(profile.fingerprint.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasTz = !(profile.fingerprint.timezone ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasUA = !(profile.fingerprint.userAgent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasLang || hasTz || hasUA || profile.fingerprint.canvasNoise
    }

    func alignedGeo(for profile: BrowserProfile) -> ProxyGeoAlignment? {
        guard profile.fingerprint.autoAlignProxyGeo != false,
              let geo = profile.fingerprint.resolvedGeo,
              geo.status == "aligned" else {
            return nil
        }
        return geo
    }

    func effectiveLanguage(for profile: BrowserProfile) -> String? {
        if let manual = profile.fingerprint.language?.trimmingCharacters(in: .whitespacesAndNewlines),
           !manual.isEmpty {
            return manual
        }
        if let geoLang = alignedGeo(for: profile)?.language?.trimmingCharacters(in: .whitespacesAndNewlines),
           !geoLang.isEmpty {
            return geoLang
        }
        return nil
    }

    func effectiveTimezone(for profile: BrowserProfile) -> String? {
        if let rawManual = profile.fingerprint.timezone?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawManual.isEmpty,
           let normalized = ProfilePresets.normalizeTimezoneInput(rawManual),
           TimeZone(identifier: normalized) != nil {
            return normalized
        }
        if let geoTz = alignedGeo(for: profile)?.timezone?.trimmingCharacters(in: .whitespacesAndNewlines),
           !geoTz.isEmpty,
           TimeZone(identifier: geoTz) != nil {
            return geoTz
        }
        return nil
    }

    func effectiveGeolocation(for profile: BrowserProfile) -> (latitude: Double, longitude: Double)? {
        guard let geo = alignedGeo(for: profile),
              let lat = geo.latitude, let lon = geo.longitude,
              lat.isFinite, lon.isFinite else {
            return nil
        }
        return (lat, lon)
    }

    func effectiveSeed(for profile: BrowserProfile) -> UInt32 {
        if let s = profile.fingerprint.fingerprintSeed, s > 0 {
            return s
        }
        var h: UInt32 = 0x811c9dc5
        let input = profile.id.isEmpty ? "default" : profile.id
        for byte in input.utf8 {
            h ^= UInt32(byte)
            h = h &* 0x01000193
        }
        return h == 0 ? 1 : h
    }

    static func generateRandomSeed() -> UInt32 {
        UInt32.random(in: 1...UInt32.max)
    }

    // MARK: - Stealth Fingerprint Injection Script (Zero window.__* Globals)

    func fingerprintUserScript(for profile: BrowserProfile) -> WKUserScript? {
        guard effectiveSpoofingEnabled(for: profile) else {
            return nil
        }

        let lang = effectiveLanguage(for: profile)
        let languages: [String]? = {
            guard let lang else { return nil }
            if let dash = lang.firstIndex(of: "-") {
                let base = String(lang[..<dash])
                if !base.isEmpty && base != lang {
                    return [lang, base]
                }
            }
            return [lang]
        }()
        let tz = effectiveTimezone(for: profile)
        let platform = profile.fingerprint.platform?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePlatform = (platform?.isEmpty == false) ? platform : nil
        let hc = (profile.fingerprint.hardwareConcurrency ?? 0) > 0 ? profile.fingerprint.hardwareConcurrency : nil
        let dm = (profile.fingerprint.deviceMemory ?? 0) > 0 ? profile.fingerprint.deviceMemory : nil
        let geo = effectiveGeolocation(for: profile)
        let canvasNoise = profile.fingerprint.canvasNoise

        guard lang != nil || tz != nil || effectivePlatform != nil || hc != nil || dm != nil || geo != nil || canvasNoise else {
            cachedFpScripts.removeValue(forKey: profile.id)
            return nil
        }

        let seedStr = String(effectiveSeed(for: profile))
        let hcStr = hc.map { String($0) } ?? ""
        let dmStr = dm.map { String($0) } ?? ""
        let geoStr = geo.map { "\($0.latitude),\($0.longitude)" } ?? ""
        let canvasStr = canvasNoise ? "1" : "0"
        let sigParts: [String] = [
            seedStr,
            lang ?? "",
            tz ?? "",
            effectivePlatform ?? "",
            hcStr,
            dmStr,
            geoStr,
            canvasStr,
        ]
        let sig = sigParts.joined(separator: "|")
        if let cached = cachedFpScripts[profile.id], cached.sig == sig {
            return cached.script
        }

        var payload: [String: Any] = [
            "seed": effectiveSeed(for: profile),
            "canvasNoise": canvasNoise,
        ]
        if let lang { payload["language"] = lang }
        if let languages { payload["languages"] = languages }
        if let tz { payload["timezone"] = tz }
        if let effectivePlatform { payload["platform"] = effectivePlatform }
        if let hc { payload["hardwareConcurrency"] = hc }
        if let dm { payload["deviceMemory"] = dm }
        if let geo {
            payload["geolocation"] = ["latitude": geo.latitude, "longitude": geo.longitude]
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let rawJson = String(data: jsonData, encoding: .utf8) else {
            return nil
        }
        let serialized = rawJson
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            .replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)

        let js = """
        (() => {
          'use strict';
          try {
            const bypassRe = /^(accounts\\.google\\.com|accounts\\.youtube\\.com|myaccount\\.google\\.com|gds\\.google\\.com|consent\\.google\\.com|ogs\\.google\\.com|gemini\\.google\\.com|aistudio\\.google\\.com)$/;
            const curHost = (typeof location !== 'undefined' && location.hostname ? location.hostname : '').toLowerCase();
            let shouldBypass = bypassRe.test(curHost);
            if (!shouldBypass && !curHost && typeof location !== 'undefined') {
              try {
                const origins = location.ancestorOrigins;
                if (origins && origins.length > 0) {
                  for (let i = 0; i < origins.length; i += 1) {
                    const h = new URL(origins[i]).hostname.toLowerCase();
                    if (bypassRe.test(h)) { shouldBypass = true; break; }
                  }
                }
              } catch {}
              if (!shouldBypass && typeof window !== 'undefined' && window.top && window.top !== window) {
                try {
                  const topHost = String(window.top.location && window.top.location.hostname || '').toLowerCase();
                  if (bypassRe.test(topHost)) shouldBypass = true;
                } catch {}
              }
            }
            if (shouldBypass) return;

            const GUARD_SYM = Symbol();
            if (Function.prototype[GUARD_SYM]) return;
            const nativeMap = new WeakMap();
            try {
              Object.defineProperty(Function.prototype, GUARD_SYM, {
                value: true,
                enumerable: false,
                configurable: false,
              });
            } catch {}

            const incoming = \(serialized);
            const seed = (Number(incoming.seed) >>> 0) || 1;
            let toStringPatched = false;

            const ensureToStringPatched = () => {
              if (toStringPatched) return;
              toStringPatched = true;
              const origToString = Function.prototype.toString;
              const maskedToString = ({
                toString() {
                  if (typeof this === 'function' && nativeMap.has(this)) {
                    return nativeMap.get(this);
                  }
                  return Reflect.apply(origToString, this, arguments);
                }
              }).toString;
              try {
                Object.defineProperty(maskedToString, 'length', { value: 0, writable: false, enumerable: false, configurable: true });
              } catch {}
              nativeMap.set(maskedToString, 'function toString() { [native code] }');
              try {
                Object.defineProperty(Function.prototype, 'toString', {
                  value: maskedToString,
                  writable: true,
                  enumerable: false,
                  configurable: true,
                });
              } catch {}
            };

            const maskNative = (impl, name, expectedLength) => {
              if (typeof impl !== 'function') return impl;
              ensureToStringPatched();
              const label = name !== undefined && name !== null ? String(name) : (impl.name || '');
              const len = typeof expectedLength === 'number' && Number.isFinite(expectedLength) && expectedLength >= 0 ? expectedLength : impl.length;
              const fn = ({
                [label](...args) {
                  return Reflect.apply(impl, this, args);
                }
              })[label];
              try {
                Object.defineProperty(fn, 'length', { value: len, writable: false, enumerable: false, configurable: true });
              } catch {}
              nativeMap.set(fn, 'function ' + label + '() { [native code] }');
              return fn;
            };

            const registerNativeString = (fn, label) => {
              if (typeof fn !== 'function') return fn;
              ensureToStringPatched();
              nativeMap.set(fn, 'function ' + String(label) + '() { [native code] }');
              return fn;
            };

            const installNavGetter = (prop, getValue) => {
              const navProto = typeof Navigator !== 'undefined' ? Navigator.prototype : null;
              const origDesc = navProto ? Object.getOwnPropertyDescriptor(navProto, prop) : null;
              const origGet = origDesc && origDesc.get ? origDesc.get : null;
              const getter = maskNative(function() {
                if (origGet) {
                  const nativeVal = origGet.call(this);
                  const override = getValue();
                  return override !== undefined ? override : nativeVal;
                }
                if (typeof Navigator !== 'undefined' && !(this instanceof Navigator)) {
                  throw new TypeError('Illegal invocation');
                }
                return getValue();
              }, 'get ' + prop, 0);
              let definedOnProto = false;
              try {
                if (navProto) {
                  Object.defineProperty(navProto, prop, { get: getter, enumerable: true, configurable: true });
                  definedOnProto = true;
                }
              } catch {}
              try {
                if (typeof navigator !== 'undefined' && (!definedOnProto || Object.prototype.hasOwnProperty.call(navigator, prop))) {
                  Object.defineProperty(navigator, prop, { get: getter, enumerable: true, configurable: true });
                }
              } catch {}
            };

            if (typeof navigator !== 'undefined' && navigator.webdriver === true) {
              installNavGetter('webdriver', () => false);
            }
            if (incoming.platform) {
              installNavGetter('platform', () => String(incoming.platform));
            }
            if (typeof incoming.hardwareConcurrency === 'number' && incoming.hardwareConcurrency > 0) {
              installNavGetter('hardwareConcurrency', () => incoming.hardwareConcurrency);
            }
            if (typeof incoming.deviceMemory === 'number' && incoming.deviceMemory > 0) {
              installNavGetter('deviceMemory', () => incoming.deviceMemory);
            }

            const targetLang = incoming.language ? String(incoming.language).trim() : '';
            const targetLangs = Array.isArray(incoming.languages) && incoming.languages.length > 0
              ? incoming.languages.slice()
              : (targetLang ? [targetLang] : null);
            if (targetLang) {
              installNavGetter('language', () => targetLang);
            }
            if (targetLangs) {
              installNavGetter('languages', () => Object.freeze(targetLangs.slice()));
            }

            if (targetLang) {
              try {
                const OrigNF = Intl.NumberFormat;
                const ProxiedNF = new Proxy(OrigNF, {
                  apply(target, thisArg, args) {
                    const nextArgs = args[0] === undefined ? [targetLang, args[1]] : args;
                    return Reflect.apply(target, thisArg, nextArgs);
                  },
                  construct(target, args, newTarget) {
                    const nextArgs = args[0] === undefined ? [targetLang, args[1]] : args;
                    return Reflect.construct(target, nextArgs, newTarget);
                  }
                });
                registerNativeString(ProxiedNF, 'NumberFormat');
                Object.defineProperty(Intl, 'NumberFormat', { value: ProxiedNF, writable: true, configurable: true });
              } catch {}
            }

            // Timezone & Date Cloak (DST-accurate)
            const targetTz = incoming.timezone ? String(incoming.timezone).trim() : '';
            if (targetTz || targetLang) {
              try {
                const OrigDTF = Intl.DateTimeFormat;
                const origResolvedOptions = OrigDTF.prototype.resolvedOptions;
                const origFormatToParts = OrigDTF.prototype.formatToParts;
                let validTz = '';
                if (targetTz) {
                  try {
                    origResolvedOptions.call(new OrigDTF('en-US', { timeZone: targetTz }));
                    validTz = targetTz;
                  } catch { validTz = ''; }
                }

                const explicitTzSet = new WeakSet();
                const dtfCache = new Map();
                const getCachedFormatters = (tz) => {
                  let entry = dtfCache.get(tz);
                  if (!entry) {
                    entry = {
                      parts: new OrigDTF('en-US', {
                        timeZone: tz,
                        weekday: 'short',
                        year: 'numeric',
                        month: 'short',
                        day: '2-digit',
                        hour: '2-digit',
                        minute: '2-digit',
                        second: '2-digit',
                        hourCycle: 'h23',
                      }),
                      numeric: new OrigDTF('en-US', {
                        timeZone: tz,
                        year: 'numeric',
                        month: '2-digit',
                        day: '2-digit',
                        hour: '2-digit',
                        minute: '2-digit',
                        second: '2-digit',
                        hourCycle: 'h23',
                      }),
                      longOffset: new OrigDTF('en-US', { timeZone: tz, timeZoneName: 'longOffset' }),
                      longName: new OrigDTF('en-US', { timeZone: tz, timeZoneName: 'long' }),
                    };
                    dtfCache.set(tz, entry);
                  }
                  return entry;
                };

                const extractPartMap = (dtf, date) => {
                  const list = origFormatToParts.call(dtf, date);
                  const map = Object.create(null);
                  for (let i = 0; i < list.length; i += 1) {
                    map[list[i].type] = list[i].value;
                  }
                  return map;
                };

                const computeOffsetMinutes = (date, tz, cached) => {
                  const ms = date.getTime();
                  try {
                    const np = extractPartMap(cached.numeric, date);
                    const yr = Number(np.year);
                    const mo = Number(np.month);
                    const da = Number(np.day);
                    const hr = Number(np.hour) % 24;
                    const mi = Number(np.minute);
                    const sc = Number(np.second);
                    if (Number.isFinite(yr) && Number.isFinite(mo) && Number.isFinite(da)) {
                      const localDate = new Date(0);
                      localDate.setUTCFullYear(yr, mo - 1, da);
                      localDate.setUTCHours(hr, mi, sc, 0);
                      const utcWholeSecMs = Math.floor(ms / 1000) * 1000;
                      const diffMin = Math.round((utcWholeSecMs - localDate.getTime()) / 60000);
                      return diffMin === 0 ? 0 : diffMin;
                    }
                  } catch {}
                  const loParts = extractPartMap(cached.longOffset, date);
                  const raw = String(loParts.timeZoneName || 'GMT');
                  const m = raw.match(/GMT([+-])(\\d{2}):(\\d{2})/);
                  if (!m) return 0;
                  const mins = Number(m[2]) * 60 + Number(m[3]);
                  const signed = m[1] === '+' ? -mins : mins;
                  return signed === 0 ? 0 : signed;
                };

                const formatGmtOffset = (offsetMinutes) => {
                  const sign = offsetMinutes <= 0 ? '+' : '-';
                  const abs = Math.abs(offsetMinutes);
                  const h = String(Math.floor(abs / 60)).padStart(2, '0');
                  const m = String(abs % 60).padStart(2, '0');
                  return 'GMT' + sign + h + m;
                };

                const formatDateParts = (date, tz) => {
                  const cached = getCachedFormatters(tz);
                  const p = extractPartMap(cached.parts, date);
                  const offMin = computeOffsetMinutes(date, tz, cached);
                  const gmt = formatGmtOffset(offMin);
                  const lp = extractPartMap(cached.longName, date);
                  const tzLong = lp.timeZoneName || gmt;
                  const yearStr = String(p.year || '').padStart(4, '0');
                  const hourStr = String(Number(p.hour) % 24).padStart(2, '0');
                  return {
                    offMin,
                    datePart: p.weekday + ' ' + p.month + ' ' + p.day + ' ' + yearStr,
                    timePart: hourStr + ':' + p.minute + ':' + p.second + ' ' + gmt + ' (' + tzLong + ')',
                  };
                };

                OrigDTF.prototype.resolvedOptions = maskNative(function resolvedOptions() {
                  const opts = origResolvedOptions.apply(this, arguments);
                  if (explicitTzSet.has(this) || !validTz) return opts;
                  return { ...opts, timeZone: validTz };
                }, 'resolvedOptions', origResolvedOptions.length);

                const patchDtfArgs = (args) => {
                  const nextLoc = args[0] === undefined && targetLang ? targetLang : args[0];
                  const hasExplicitTz = Boolean(args[1] && typeof args[1] === 'object' && args[1].timeZone !== undefined);
                  if (!validTz || hasExplicitTz) {
                    return { nextArgs: args[0] === undefined && targetLang ? [nextLoc, args[1]] : args, explicit: hasExplicitTz };
                  }
                  const nextOpts = args[1] && typeof args[1] === 'object' ? { ...args[1], timeZone: validTz } : { timeZone: validTz };
                  return { nextArgs: [nextLoc, nextOpts], explicit: false };
                };

                const ProxiedDTF = new Proxy(OrigDTF, {
                  apply(target, thisArg, args) {
                    const { nextArgs, explicit } = patchDtfArgs(args);
                    const inst = Reflect.apply(target, thisArg, nextArgs);
                    if (explicit && inst && typeof inst === 'object') explicitTzSet.add(inst);
                    return inst;
                  },
                  construct(target, args, newTarget) {
                    const { nextArgs, explicit } = patchDtfArgs(args);
                    const inst = Reflect.construct(target, nextArgs, newTarget);
                    if (explicit && inst && typeof inst === 'object') explicitTzSet.add(inst);
                    return inst;
                  }
                });
                registerNativeString(ProxiedDTF, 'DateTimeFormat');
                Object.defineProperty(Intl, 'DateTimeFormat', { value: ProxiedDTF, writable: true, configurable: true });

                if (validTz) {
                  const origGetTimezoneOffset = Date.prototype.getTimezoneOffset;
                  Date.prototype.getTimezoneOffset = maskNative(function getTimezoneOffset() {
                    const ms = this.getTime();
                    if (Number.isNaN(ms)) return NaN;
                    try {
                      return computeOffsetMinutes(this, validTz, getCachedFormatters(validTz));
                    } catch { return origGetTimezoneOffset.call(this); }
                  }, 'getTimezoneOffset', origGetTimezoneOffset.length);

                  const origToString = Date.prototype.toString;
                  Date.prototype.toString = maskNative(function toString() {
                    const ms = this.getTime();
                    if (Number.isNaN(ms)) return 'Invalid Date';
                    try {
                      const info = formatDateParts(this, validTz);
                      return info.datePart + ' ' + info.timePart;
                    } catch { return origToString.call(this); }
                  }, 'toString', origToString.length);

                  const origToTimeString = Date.prototype.toTimeString;
                  Date.prototype.toTimeString = maskNative(function toTimeString() {
                    const ms = this.getTime();
                    if (Number.isNaN(ms)) return 'Invalid Date';
                    try {
                      return formatDateParts(this, validTz).timePart;
                    } catch { return origToTimeString.call(this); }
                  }, 'toTimeString', origToTimeString.length);

                  const origToDateString = Date.prototype.toDateString;
                  Date.prototype.toDateString = maskNative(function toDateString() {
                    const ms = this.getTime();
                    if (Number.isNaN(ms)) return 'Invalid Date';
                    try {
                      return formatDateParts(this, validTz).datePart;
                    } catch { return origToDateString.call(this); }
                  }, 'toDateString', origToDateString.length);
                }

                const wrapLocaleMethod = (origFn, name) => maskNative(function(locales, options) {
                  const nextLocales = locales === undefined && targetLang ? targetLang : locales;
                  if (!validTz || (options && typeof options === 'object' && options.timeZone !== undefined)) {
                    return origFn.call(this, nextLocales, options);
                  }
                  const nextOpts = options && typeof options === 'object' ? { ...options, timeZone: validTz } : { timeZone: validTz };
                  return origFn.call(this, nextLocales, nextOpts);
                }, name, origFn.length);

                Date.prototype.toLocaleString = wrapLocaleMethod(Date.prototype.toLocaleString, 'toLocaleString');
                Date.prototype.toLocaleDateString = wrapLocaleMethod(Date.prototype.toLocaleDateString, 'toLocaleDateString');
                Date.prototype.toLocaleTimeString = wrapLocaleMethod(Date.prototype.toLocaleTimeString, 'toLocaleTimeString');
              } catch {}
            }

            // Geolocation Alignment
            if (incoming.geolocation && typeof incoming.geolocation.latitude === 'number' && typeof incoming.geolocation.longitude === 'number') {
              try {
                const geoProto = typeof Geolocation !== 'undefined' ? Geolocation.prototype : null;
                if (geoProto && typeof navigator !== 'undefined' && navigator.geolocation) {
                  const jitterLat = (((seed % 1000) / 1000) - 0.5) * 0.004;
                  const jitterLon = ((((seed >> 8) % 1000) / 1000) - 0.5) * 0.004;
                  const makePos = () => ({
                    coords: {
                      latitude: incoming.geolocation.latitude + jitterLat,
                      longitude: incoming.geolocation.longitude + jitterLon,
                      altitude: null,
                      accuracy: 25,
                      altitudeAccuracy: null,
                      heading: null,
                      speed: null,
                    },
                    timestamp: Date.now(),
                  });
                  let nextWatchId = 1;
                  geoProto.getCurrentPosition = maskNative(function getCurrentPosition(success) {
                    if (typeof success === 'function') {
                      setTimeout(() => { try { success(makePos()); } catch {} }, 18);
                    }
                  }, 'getCurrentPosition', 1);
                  geoProto.watchPosition = maskNative(function watchPosition(success) {
                    const id = nextWatchId++;
                    if (typeof success === 'function') {
                      setTimeout(() => { try { success(makePos()); } catch {} }, 18);
                    }
                    return id;
                  }, 'watchPosition', 1);
                }
              } catch {}
            }

            // Deterministic Idempotent Canvas 2D Noise
            if (incoming.canvasNoise === true) {
              try {
                const hasEnoughUniqueColors = (data) => {
                  const pixelCount = Math.floor(data.length / 4);
                  if (pixelCount < 8) return false;
                  const stride = pixelCount > 4096 ? Math.floor(pixelCount / 4096) : 1;
                  const seen = new Set();
                  for (let p = 0; p < pixelCount; p += stride) {
                    const idx = p * 4;
                    const key = ((data[idx] << 24) | (data[idx + 1] << 16) | ((data[idx + 2] & ~1) << 8) | data[idx + 3]) >>> 0;
                    seen.add(key);
                    if (seen.size >= 8) return true;
                  }
                  return false;
                };
                const coordBit = (x, y, baseSeed) => {
                  let h = (baseSeed ^ Math.imul(x | 0, 0x9e3779b1) ^ Math.imul(y | 0, 0x85ebca77)) >>> 0;
                  h ^= h >>> 16;
                  h = Math.imul(h, 0x7feb352d) >>> 0;
                  h ^= h >>> 15;
                  h = Math.imul(h, 0x846ca68b) >>> 0;
                  h ^= h >>> 16;
                  return h & 1;
                };
                const perturbImageBytes = (data, width, height, offsetX = 0, offsetY = 0) => {
                  const w = Math.floor(Number(width) || 0);
                  const h = Math.floor(Number(height) || 0);
                  if (!data || w < 3 || h < 3 || data.length < w * h * 4) return;
                  if (!hasEnoughUniqueColors(data)) return;
                  const step = Math.max(1, Math.floor((w * h) / 48));
                  for (let y = 0; y < h; y += step) {
                    for (let x = 0; x < w; x += step) {
                      const idx = (y * w + x) * 4;
                      if (data[idx + 3] === 0) continue;
                      const bit = coordBit(x + offsetX, y + offsetY, seed);
                      data[idx + 2] = (data[idx + 2] & ~1) | bit;
                    }
                  }
                };
                const origGetImageData = CanvasRenderingContext2D.prototype.getImageData;
                CanvasRenderingContext2D.prototype.getImageData = maskNative(function getImageData(sx, sy, sw, sh) {
                  const img = origGetImageData.apply(this, arguments);
                  try {
                    perturbImageBytes(img.data, img.width, img.height, Math.floor(sx || 0), Math.floor(sy || 0));
                  } catch {}
                  return img;
                }, 'getImageData', origGetImageData.length);

                const origToDataURL = HTMLCanvasElement.prototype.toDataURL;
                HTMLCanvasElement.prototype.toDataURL = maskNative(function toDataURL() {
                  try {
                    const ctx = this.getContext('2d');
                    if (ctx && this.width >= 3 && this.height >= 3) {
                      const img = origGetImageData.call(ctx, 0, 0, this.width, this.height);
                      if (hasEnoughUniqueColors(img.data)) {
                        const clone = document.createElement('canvas');
                        clone.width = this.width;
                        clone.height = this.height;
                        const cctx = clone.getContext('2d');
                        if (cctx) {
                          perturbImageBytes(img.data, img.width, img.height, 0, 0);
                          cctx.putImageData(img, 0, 0);
                          return origToDataURL.apply(clone, arguments);
                        }
                      }
                    }
                  } catch {}
                  return origToDataURL.apply(this, arguments);
                }, 'toDataURL', origToDataURL.length);
              } catch {}
            }
          } catch {}
        })();
        """

        let script = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        cachedFpScripts[profile.id] = (sig: sig, script: script)
        return script
    }

    // MARK: - Proxy Exit Geo Probing

    func probeExitGeo(for profile: BrowserProfile) async -> ProxyGeoAlignment {
        let sig = proxySignature(for: profile)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        cfg.waitsForConnectivity = false
        if profile.proxyMode == .custom {
            if let proxyConfig = Self.buildProxyConfiguration(from: profile.proxyRules) {
                cfg.proxyConfigurations = [proxyConfig]
            } else {
                return ProxyGeoAlignment(
                    profileId: profile.id,
                    proxySig: sig,
                    status: "failed",
                    updatedAt: Date().timeIntervalSince1970 * 1000,
                    error: L10n.t("代理地址格式无效，无法探测出口 IP", "Invalid custom proxy format")
                )
            }
        }

        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let endpoints = [
            "https://ipwho.is/",
            "https://ipinfo.io/json",
            "https://api.ip.sb/geoip",
        ]
        var lastErr = "Network error"

        for rawUrl in endpoints {
            guard let url = URL(string: rawUrl) else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    lastErr = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
                    continue
                }
                if rawUrl.contains("ipwho.is"), let success = json["success"] as? Bool, !success {
                    lastErr = (json["message"] as? String) ?? "ipwho.is failed"
                    continue
                }
                guard let ip = (json["ip"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty else {
                    continue
                }
                let countryCode = ((json["country_code"] as? String) ?? (json["country"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let city = (json["city"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawTz: String? = {
                    if let tzObj = json["timezone"] as? [String: Any] {
                        return (tzObj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return (json["timezone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                let validTz = (rawTz.flatMap { TimeZone(identifier: $0) != nil ? $0 : nil })
                    ?? countryCode.flatMap { ProfilePresets.countryPrimaryTimezones[$0] }
                let lang = ProfilePresets.mapCountryToLocale(countryCode)

                var lat = Self.asDouble(json["latitude"])
                var lon = Self.asDouble(json["longitude"])
                if lat == nil || lon == nil, let loc = json["loc"] as? String, loc.contains(",") {
                    let parts = loc.split(separator: ",")
                    if parts.count == 2 {
                        lat = Double(parts[0].trimmingCharacters(in: .whitespaces))
                        lon = Double(parts[1].trimmingCharacters(in: .whitespaces))
                    }
                }

                return ProxyGeoAlignment(
                    profileId: profile.id,
                    proxySig: sig,
                    status: "aligned",
                    ip: ip,
                    countryCode: countryCode,
                    city: city,
                    timezone: validTz,
                    language: lang,
                    latitude: lat,
                    longitude: lon,
                    updatedAt: Date().timeIntervalSince1970 * 1000,
                    error: nil
                )
            } catch {
                lastErr = error.localizedDescription
            }
        }

        return ProxyGeoAlignment(
            profileId: profile.id,
            proxySig: sig,
            status: "failed",
            updatedAt: Date().timeIntervalSince1970 * 1000,
            error: lastErr
        )
    }

    private nonisolated static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double, d.isFinite { return d }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
            return d
        }
        return nil
    }

    // MARK: - Storage & Cookie Management

    func clearData(for profile: BrowserProfile) async {
        let store = dataStore(for: profile)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    func cookieSummary(for profile: BrowserProfile) async -> (total: Int, domains: [(domain: String, count: Int)]) {
        let store = dataStore(for: profile)
        let allCookies = await store.httpCookieStore.allCookies()
        var grouped: [String: Int] = [:]
        for cookie in allCookies {
            let raw = cookie.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let clean = raw.hasPrefix(".") ? String(raw.dropFirst()) : raw
            let key = clean.isEmpty ? "unknown" : clean
            grouped[key, default: 0] += 1
        }
        let sorted = grouped
            .map { (domain: $0.key, count: $0.value) }
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.domain < $1.domain
            }
        return (total: allCookies.count, domains: sorted)
    }

    func removeDataStore(for profileId: String) async {
        guard profileId != "default" else { return }
        cache.removeValue(forKey: profileId)
        try? await WKWebsiteDataStore.remove(forIdentifier: deterministicUUID(for: profileId))
    }

    private func deterministicUUID(for id: String) -> UUID {
        let hash = SHA256.hash(data: Data("prism-profile:\(id)".utf8))
        var bytes = Array(hash.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let tuple = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }
}
