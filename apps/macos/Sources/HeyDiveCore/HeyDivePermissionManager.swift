import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Security

public enum HeyDivePermissionManager {
    private static var binaryStateURL: URL {
        HeyDiveConfigStore.primaryConfigDir.appendingPathComponent("binary-state.json", isDirectory: false)
    }

    private static var screenProbeMarkerURL: URL {
        HeyDiveConfigStore.primaryConfigDir.appendingPathComponent(".screen-probe-granted", isDirectory: false)
    }

    /// Cached in-process result of CGPreflightScreenCaptureAccess() at startup so we never spam
    /// synchronous TCCAccessRequest() IPC in UI polling timers (SkyLight caches preflight per-process anyway).
    private static var processLaunchScreenGranted: Bool?

    private struct BinaryPermissionState: Codable {
        var identity: String
        var didCleanStaleTCC: Bool
        var didNativePromptScreen: Bool
        var didNativePromptAX: Bool
        var didNativePromptMic: Bool
        var userSkippedAX: Bool
    }

    /// What macOS ties permissions to: the app's designated requirement. It stays the same between
    /// versions signed with the same certificate, and differs for every ad-hoc signed build.
    public static let signingIdentity: String = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code = code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode = staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement = requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text = text
        else { return "unknown" }
        return text as String
    }()

    private static func loadState(for identity: String) -> BinaryPermissionState {
        if let data = try? Data(contentsOf: binaryStateURL),
           let decoded = try? JSONDecoder().decode(BinaryPermissionState.self, from: data),
           decoded.identity == identity {
            return decoded
        }
        return BinaryPermissionState(
            identity: identity,
            didCleanStaleTCC: false,
            didNativePromptScreen: false,
            didNativePromptAX: false,
            didNativePromptMic: false,
            userSkippedAX: false
        )
    }

    private static func saveState(_ state: BinaryPermissionState) {
        let fm = FileManager.default
        try? fm.createDirectory(at: HeyDiveConfigStore.primaryConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: binaryStateURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: binaryStateURL.path)
        }
    }

    /// Lightweight `<10ms` entry point for `--probe-screen`: runs in a fresh LaunchServices process
    /// (clean SkyLight preflight cache, zero UI/WebKit) to detect live when the user toggles Screen Recording ON.
    public static func runScreenProbeAndExit() -> Never {
        if CGPreflightScreenCaptureAccess() {
            let fm = FileManager.default
            try? fm.createDirectory(at: HeyDiveConfigStore.primaryConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? Data("1".utf8).write(to: screenProbeMarkerURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: screenProbeMarkerURL.path)
        }
        exit(0)
    }

    public static func clearScreenProbeMarker() {
        try? FileManager.default.removeItem(at: screenProbeMarkerURL)
    }

    public static func consumeScreenProbeMarker() -> Bool {
        let path = screenProbeMarkerURL.path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        try? FileManager.default.removeItem(at: screenProbeMarkerURL)
        return true
    }

    /// Spawns a hidden, non-activating LaunchServices probe (`--probe-screen`) to check fresh TCC state
    /// without triggering any permission dialog.
    public static func launchAsyncScreenProbe() {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let targetApp = bundlePath.hasSuffix(".app") ? bundlePath : "/Applications/HeyDive.app"
        guard FileManager.default.fileExists(atPath: targetApp) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-j", "-n", "-a", targetApp, "--args", "--probe-screen"]
        try? proc.run()
    }

    /// Removes duplicate non-active HeyDive.app registrations from macOS LaunchServices
    /// so System Settings -> Privacy & Security never displays duplicate "HeyDive" rows.
    public static func unregisterDuplicateAppBundles() {
        let activeAppPath = Bundle.main.bundleURL.standardizedFileURL.path
        guard activeAppPath.hasSuffix(".app") else { return }

        guard let cfURLs = LSCopyApplicationURLsForBundleIdentifier(HeyDiveConfigStore.bundleIdentifier as CFString, nil)?.takeRetainedValue() as? [URL] else {
            return
        }
        let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregister) else { return }

        for url in cfURLs {
            let candidate = url.standardizedFileURL.path
            if candidate != activeAppPath && candidate.hasSuffix(".app") {
                HeyDiveLogger.info("permission.unregister_duplicate_bundle", fields: ["stale_path": candidate])
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: lsregister)
                proc.arguments = ["-u", candidate]
                try? proc.run()
                proc.waitUntilExit()
            }
        }
    }

    public static func reconcileOnLaunch() {
        clearScreenProbeMarker()
        unregisterDuplicateAppBundles()

        var state = loadState(for: signingIdentity)

        let initialScreen = CGPreflightScreenCaptureAccess()
        processLaunchScreenGranted = initialScreen

        guard !state.didCleanStaleTCC else { return }

        let hasAX = AXIsProcessTrusted()
        let hadPriorInstall = FileManager.default.fileExists(atPath: binaryStateURL.path)
            || UserDefaults.standard.bool(forKey: "heydive_onboarding_completed")

        if hadPriorInstall {
            if !initialScreen {
                resetTCCService("ScreenCapture")
            }
            if !hasAX {
                resetTCCService("Accessibility")
            }
        }

        state.didCleanStaleTCC = true
        saveState(state)
    }

    public static func resetTCCService(_ service: String) {
        HeyDiveLogger.info("permission.auto_clean_stale_tcc", fields: ["service": service])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", service, HeyDiveConfigStore.bundleIdentifier]
        try? proc.run()
        proc.waitUntilExit()
    }

    /// Reads cached startup ScreenCapture status (zero repeated TCC IPC spam).
    public static func hasScreenPermission(verifiedInSession: Bool = false) -> Bool {
        if verifiedInSession {
            processLaunchScreenGranted = true
            return true
        }
        if let cached = processLaunchScreenGranted {
            return cached
        }
        let granted = CGPreflightScreenCaptureAccess()
        processLaunchScreenGranted = granted
        return granted
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func didUserSkipAccessibility() -> Bool {
        let state = loadState(for: signingIdentity)
        return state.userSkippedAX
    }

    public static func markUserSkippedAccessibility() {
        var state = loadState(for: signingIdentity)
        state.userSkippedAX = true
        saveState(state)
    }

    public static func needsPermissionGuide(screenVerified: Bool) -> Bool {
        if HeyDiveConfigStore.loadAPIKey().isEmpty { return true }
        if !hasScreenPermission(verifiedInSession: screenVerified) { return true }
        if !hasAccessibilityPermission() && !didUserSkipAccessibility() { return true }
        return false
    }

    public static func triggerScreenPermissionAction() {
        var state = loadState(for: signingIdentity)
        if !state.didNativePromptScreen {
            state.didNativePromptScreen = true
            saveState(state)
            HeyDiveLogger.info("permission.native_prompt_screen_once")
            _ = CGRequestScreenCaptureAccess()
        } else {
            HeyDiveLogger.info("permission.open_screen_settings_direct")
            openPrivacyPane("Privacy_ScreenCapture")
        }
    }

    public static func triggerAccessibilityPermissionAction() {
        var state = loadState(for: signingIdentity)
        if !state.didNativePromptAX {
            state.didNativePromptAX = true
            saveState(state)
            HeyDiveLogger.info("permission.native_prompt_ax_once")
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let opts = [key: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        } else {
            HeyDiveLogger.info("permission.open_ax_settings_direct")
            openPrivacyPane("Privacy_Accessibility")
        }
    }

    public static func requestMicrophoneIfNeeded(completion: ((Bool) -> Void)? = nil) {
        let st = AVCaptureDevice.authorizationStatus(for: .audio)
        if st == .authorized {
            completion?(true)
            return
        }
        guard st == .notDetermined else {
            completion?(false)
            return
        }
        var state = loadState(for: signingIdentity)
        guard !state.didNativePromptMic else {
            completion?(false)
            return
        }
        state.didNativePromptMic = true
        saveState(state)
        HeyDiveLogger.info("permission.native_prompt_mic_once")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                completion?(granted)
            }
        }
    }

    public static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
