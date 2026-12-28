import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public enum HeyDiveSessionMode: String {
    case screen = "screen"
    case voice = "voice"
}

public enum HeyDiveConfigStore {
    public static let version = "0.3.2"
    public static let bundleIdentifier = "ai.heyroute.heydive"
    public static let defaultEndpoint = "https://cn.heydive.work"
    public static let domesticSignalingPool: [String] = [
        "https://cn.heydive.work",
        "https://cn.heydive.shop",
        "https://cn.heydive.icu",
        "https://cn.heydive.fun",
        "https://cn.nordunit.cloud"
    ]

    public static func fallbackEndpoints(primary: String) -> [String] {
        let normPrimary = normalizeEndpoint(primary)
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

    public static func saveMode(_ mode: HeyDiveSessionMode) {
        let ep = loadEndpoint()
        save(endpoint: ep, apiKey: "", provider: "heyroute-realtime-v1", mode: mode)
    }

    public static func save(endpoint: String, apiKey: String, provider: String = "heyroute-realtime-v1", mode: HeyDiveSessionMode? = nil) {
        let fm = FileManager.default
        let normEP = normalizeEndpoint(endpoint)
        let normKey = normalizeKey(apiKey)
        let targetMode = mode ?? loadMode()
        try? fm.createDirectory(at: primaryConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload: [String: Any] = [
            "endpoint": normEP,
            "provider": provider,
            "mode": targetMode.rawValue
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? jsonData.write(to: configJSONURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configJSONURL.path)
        }
        if !normKey.isEmpty, let keyData = (normKey + "\n").data(using: .utf8) {
            try? keyData.write(to: keyFileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
        }
        UserDefaults.standard.set(normEP, forKey: "heydive_base_url")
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
