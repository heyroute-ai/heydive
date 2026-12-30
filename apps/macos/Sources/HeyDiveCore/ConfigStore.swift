import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public enum HeyDiveSessionMode: String {
    case dictate = "dictate"
    case voice = "voice"
    case screen = "screen"
}

public struct HeyDiveVoiceOption: Equatable {
    public let id: String
    public let name: String
    public let desc: String
    public let accent: String

    public init(id: String, name: String, desc: String, accent: String) {
        self.id = id
        self.name = name
        self.desc = desc
        self.accent = accent
    }
}

public enum HeyDiveConfigStore {
    public static let version = "0.6.0"
    /// Ed25519 key that signs `latest.json` (scripts/make-update-manifest.mjs). Empty turns updating off.
    public static let updatePublicKey = "FIuLeuVEnZKxYwrxoCcJqKkDjH9zj5HtMUAedlojcf0="
    public static let defaultVoice = "marin"
    public static let curatedVoices: [HeyDiveVoiceOption] = [
        HeyDiveVoiceOption(id: "marin", name: "Marin", desc: "明亮自然 · 官方默认", accent: "bright"),
        HeyDiveVoiceOption(id: "cove", name: "Cove", desc: "沉稳温和 · 适合长聊", accent: "warm"),
        HeyDiveVoiceOption(id: "shimmer", name: "Shimmer", desc: "清澈轻盈 · 响应灵动", accent: "crisp"),
        HeyDiveVoiceOption(id: "ash", name: "Ash", desc: "低沉磁性 · 质感克制", accent: "deep"),
        HeyDiveVoiceOption(id: "coral", name: "Coral", desc: "活泼亲切 · 节奏轻快", accent: "lively"),
        HeyDiveVoiceOption(id: "sage", name: "Sage", desc: "理性平和 · 条理清晰", accent: "calm"),
        HeyDiveVoiceOption(id: "echo", name: "Echo", desc: "干练均衡 · 商务感强", accent: "balanced"),
        HeyDiveVoiceOption(id: "alloy", name: "Alloy", desc: "中性经典 · 通用百搭", accent: "classic")
    ]
    public static let bundleIdentifier = "ai.heyroute.heydive"
    public static let defaultEndpoint = "https://cn.heydive.work"
    public static let defaultSite = "https://heyroute.cn"
    public static let domesticSignalingPool: [String] = [
        "https://cn.heydive.work",
        "https://cn.heydive.shop",
        "https://cn.heydive.icu",
        "https://cn.heydive.fun",
        "https://cn.nordunit.cloud"
    ]

    private static func cliArgValue(_ flag: String) -> String? {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            let val = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty { return val }
        }
        let prefix = flag + "="
        for arg in args where arg.hasPrefix(prefix) {
            let val = String(arg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty { return val }
        }
        return nil
    }

    private static func isLoopbackEndpoint(_ raw: String) -> Bool {
        let norm = normalizeEndpoint(raw).lowercased()
        return norm.hasPrefix("http://127.0.0.1")
            || norm.hasPrefix("https://127.0.0.1")
            || norm.hasPrefix("http://localhost")
            || norm.hasPrefix("https://localhost")
    }

    public static func fallbackEndpoints(primary: String) -> [String] {
        let normPrimary = normalizeEndpoint(primary)
        if isLoopbackEndpoint(normPrimary) {
            return [normPrimary]
        }
        var out: [String] = [normPrimary]
        for candidate in domesticSignalingPool where candidate != normPrimary {
            out.append(candidate)
        }
        return out
    }

    public static var primaryConfigDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/heydive", isDirectory: true)
    }

    /// Seamless compatibility directory used by HeyRoute one-sentence setup scripts.
    public static var heyrouteCompatDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/heyroute", isDirectory: true)
    }

    public static var configJSONURL: URL {
        primaryConfigDir.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var keyFileURL: URL {
        primaryConfigDir.appendingPathComponent("credential.key", isDirectory: false)
    }

    private static var compatConfigJSONURL: URL {
        heyrouteCompatDir.appendingPathComponent("skydive.json", isDirectory: false)
    }

    private static var compatKeyFileURL: URL {
        heyrouteCompatDir.appendingPathComponent("skydive.key", isDirectory: false)
    }

    public static func normalizeEndpoint(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return defaultEndpoint }
        for prefix in ["https+heydive-v1://", "https+skydive-v1://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = "https://" + String(s.dropFirst(prefix.count))
                break
            }
        }
        for prefix in ["http+heydive-v1://", "http+skydive-v1://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = "http://" + String(s.dropFirst(prefix.count))
                break
            }
        }
        if !s.lowercased().hasPrefix("https://") && !s.lowercased().hasPrefix("http://") {
            s = "https://" + s
        }
        if let qIdx = s.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            s = String(s[..<qIdx])
        }
        let suffixes = ["/v1/realtime/sd", "/realtime/sd", "/v1/skydive/sessions", "/skydive/sessions", "/v1/realtime", "/v1/live", "/v1"]
        var changed = true
        while changed {
            changed = false
            while s.hasSuffix("/") {
                s.removeLast()
                changed = true
            }
            for suffix in suffixes {
                if s.lowercased().hasSuffix(suffix) {
                    s = String(s.dropLast(suffix.count))
                    changed = true
                    break
                }
            }
        }
        return s.isEmpty ? defaultEndpoint : s
    }

    public static func normalizeKey(_ raw: String) -> String {
        var k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.lowercased().hasPrefix("bearer ") {
            k = String(k.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if (k.hasPrefix("\"") && k.hasSuffix("\"")) || (k.hasPrefix("'") && k.hasSuffix("'")) {
            k = String(k.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return k
    }

    public static func loadEndpoint() -> String {
        if let cliEP = cliArgValue("--endpoint") {
            return normalizeEndpoint(cliEP)
        }
        for url in [configJSONURL, compatConfigJSONURL] {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ep = obj["endpoint"] as? String,
               !ep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return normalizeEndpoint(ep)
            }
        }
        if let saved = UserDefaults.standard.string(forKey: "heydive_base_url"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return normalizeEndpoint(saved)
        }
        return defaultEndpoint
    }

    /// The site whose account signs in. `"site"` in config.json overrides it, for local development.
    public static func loadSite() -> String {
        guard let raw = loadConfigObject()["site"] as? String else { return defaultSite }
        let site = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
        return site.hasPrefix("https://") || site.hasPrefix("http://127.0.0.1:") ? site : defaultSite
    }

    /// Stores a key issued by the browser sign-in. A key must not be sent to a gateway that did not
    /// issue it, so an address outside HeyRoute goes back to the default one.
    public static func saveSignedInKey(_ key: String) {
        let endpoint = loadEndpoint()
        let host = URL(string: endpoint)?.host?.lowercased() ?? ""
        let known = host == "127.0.0.1" || host == "localhost" || domesticSignalingPool.contains(endpoint)
            || ["heyroute.cn", "heyroute.net", "heyroute.ai"].contains { host == $0 || host.hasSuffix("." + $0) }
        save(endpoint: known ? endpoint : defaultEndpoint, apiKey: key)
    }

    public static func loadAPIKey() -> String {
        for url in [keyFileURL, compatKeyFileURL] {
            if let data = try? Data(contentsOf: url),
               let str = String(data: data, encoding: .utf8) {
                let k = normalizeKey(str)
                if !k.isEmpty { return k }
            }
        }
        return ""
    }

    public static func loadMode() -> HeyDiveSessionMode {
        if let cliMode = cliArgValue("--mode"),
           let mode = HeyDiveSessionMode(rawValue: cliMode.lowercased()) {
            return mode
        }
        for url in [configJSONURL, compatConfigJSONURL] {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let raw = obj["mode"] as? String,
               let mode = HeyDiveSessionMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                return mode
            }
        }
        return .screen
    }

    private static func loadPersistedEndpoint() -> String? {
        for url in [configJSONURL, compatConfigJSONURL] {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ep = obj["endpoint"] as? String,
               !ep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return normalizeEndpoint(ep)
            }
        }
        return nil
    }

    private static func loadConfigObject() -> [String: Any] {
        for url in [configJSONURL, compatConfigJSONURL] {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
        }
        return [:]
    }

    public static func loadVoice() -> String {
        if let cliVoice = cliArgValue("--voice")?.lowercased(),
           curatedVoices.contains(where: { $0.id == cliVoice }) {
            return cliVoice
        }
        let obj = loadConfigObject()
        if let raw = obj["voice"] as? String {
            let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !v.isEmpty { return v }
        }
        return defaultVoice
    }

    public static func saveVoice(_ voice: String) {
        let normVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normVoice.isEmpty else { return }
        save(endpoint: nil, apiKey: "", provider: "heyroute-realtime-v1", mode: nil, voice: normVoice)
    }

    public static func loadCaptionsEnabled() -> Bool {
        if let raw = loadConfigObject()["captions_enabled"] as? Bool {
            return raw
        }
        return false
    }

    public static func saveCaptionsEnabled(_ enabled: Bool) {
        save(endpoint: nil, apiKey: "", provider: "heyroute-realtime-v1", mode: nil, captionsEnabled: enabled)
    }

    public static func loadGlobalHotkeyEnabled() -> Bool {
        if let raw = loadConfigObject()["global_hotkey_enabled"] as? Bool {
            return raw
        }
        return true
    }

    public static func saveGlobalHotkeyEnabled(_ enabled: Bool) {
        save(endpoint: nil, apiKey: "", provider: "heyroute-realtime-v1", mode: nil, globalHotkeyEnabled: enabled)
    }

    public static func saveMode(_ mode: HeyDiveSessionMode) {
        save(endpoint: nil, apiKey: "", provider: "heyroute-realtime-v1", mode: mode)
    }

    public static func save(
        endpoint: String?,
        apiKey: String,
        provider: String = "heyroute-realtime-v1",
        mode: HeyDiveSessionMode? = nil,
        voice: String? = nil,
        captionsEnabled: Bool? = nil,
        globalHotkeyEnabled: Bool? = nil
    ) {
        let fm = FileManager.default
        let existing = loadConfigObject()
        let normEP: String = {
            if let ep = endpoint, !ep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return normalizeEndpoint(ep)
            }
            if let persisted = loadPersistedEndpoint() {
                return persisted
            }
            return defaultEndpoint
        }()
        let normKey = normalizeKey(apiKey)
        let targetMode = mode ?? {
            if let raw = existing["mode"] as? String,
               let m = HeyDiveSessionMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                return m
            }
            return loadMode()
        }()
        let targetVoice = voice?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? (existing["voice"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? defaultVoice
        let targetCaptions = captionsEnabled ?? (existing["captions_enabled"] as? Bool) ?? false
        let targetHotkey = globalHotkeyEnabled ?? (existing["global_hotkey_enabled"] as? Bool) ?? true
        try? fm.createDirectory(at: primaryConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var payload = existing
        payload["endpoint"] = normEP
        payload["provider"] = provider
        payload["mode"] = targetMode.rawValue
        payload["voice"] = targetVoice
        payload["captions_enabled"] = targetCaptions
        payload["global_hotkey_enabled"] = targetHotkey
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? jsonData.write(to: configJSONURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configJSONURL.path)
        }
        if !normKey.isEmpty, let keyData = (normKey + "\n").data(using: .utf8) {
            try? keyData.write(to: keyFileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
        }
        if endpoint != nil {
            UserDefaults.standard.set(normEP, forKey: "heydive_base_url")
        }
    }

    public static func runDoctorAndExit() -> Never {
        let ep = loadEndpoint()
        let hasKey = !loadAPIKey().isEmpty
        let activeKeyPath = FileManager.default.fileExists(atPath: keyFileURL.path)
            ? keyFileURL.path
            : compatKeyFileURL.path
        let micStatus: String = {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return "authorized"
            case .denied: return "denied"
            case .restricted: return "restricted"
            case .notDetermined: return "not_determined"
            @unknown default: return "unknown"
            }
        }()
        let mode = loadMode()
        let wsBase = ep
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        let report: [String: Any] = [
            "ok": true,
            "app": "HeyDive",
            "bundle_id": bundleIdentifier,
            "version": version,
            "provider": "heyroute-realtime-v1",
            "mode": mode.rawValue,
            "endpoint": ep,
            "signaling_url": ep + "/v1/skydive/sessions",
            "realtime_sd_url": ep + "/v1/realtime/sd",
            "realtime_ws_url": wsBase + "/v1/realtime?model=gpt-realtime",
            "credential_configured": hasKey,
            "credential_path": activeKeyPath,
            "log_path": HeyDiveLogger.logFileURL.path,
            "permissions": [
                "screen_capture": CGPreflightScreenCaptureAccess(),
                "accessibility": AXIsProcessTrusted(),
                "microphone": micStatus
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let txt = String(data: data, encoding: .utf8) {
            print(txt)
        }
        exit(0)
    }
}
