import Foundation

public enum HeyDiveProviderKind: String, Codable, CaseIterable {
    case heyrouteRealtimeV1 = "heyroute-realtime-v1"
    case geminiLive = "gemini-live"
    case anthropicComputerUse = "anthropic-computer-use"
    case openAICUA = "openai-cua"
    case localVLM = "local-vlm"
}

public struct CourtesyPolicy: Sendable {
    public var pointerQuietPeriodSeconds: TimeInterval
    public var keyboardQuietPeriodSeconds: TimeInterval
    public var clickQuietPeriodSeconds: TimeInterval
    public var guardHighRiskApps: Bool

    public init(
        pointerQuietPeriodSeconds: TimeInterval = 0.65,
        keyboardQuietPeriodSeconds: TimeInterval = 0.90,
        clickQuietPeriodSeconds: TimeInterval = 0.80,
        guardHighRiskApps: Bool = true
    ) {
        self.pointerQuietPeriodSeconds = pointerQuietPeriodSeconds
        self.keyboardQuietPeriodSeconds = keyboardQuietPeriodSeconds
        self.clickQuietPeriodSeconds = clickQuietPeriodSeconds
        self.guardHighRiskApps = guardHighRiskApps
    }
}

public enum HighRiskAppRegistry {
    /// Sensitive bundle identifiers requiring explicit user awareness or safety gating before automated input.
    public static let protectedBundleIdentifiers: Set<String> = [
        // Password Managers & System Credentials
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthenticationRemoteService",
        "com.1password.1password",
        "com.1password.safari",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.LastPass",
        "com.nordsec.nordpass",
        "me.proton.pass.electron",
        "me.proton.pass.catalyst",
        // Terminal Emulators
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "com.mitchellh.ghostty",
        "com.raphaelamorim.rio",
        "dev.commandline.waveterm"
    ]

    public static func isProtected(bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier else { return false }
        return protectedBundleIdentifiers.contains(id)
    }
}
