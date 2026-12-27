import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation

public enum HeyDivePermissionManager {
    private static var binaryStateURL: URL {
        HeyDiveConfigStore.primaryConfigDir.appendingPathComponent("binary-state.json", isDirectory: false)
    }

    private struct BinaryPermissionState: Codable {
        var execSHA256: String
        var didCleanStaleTCC: Bool
        var didNativePromptScreen: Bool
        var didNativePromptAX: Bool
        var didNativePromptMic: Bool
        var userSkippedAX: Bool
    }

    public static func currentExecutableSHA256() -> String {
        guard let execURL = Bundle.main.executableURL,
              let data = try? Data(contentsOf: execURL) else {
            return "unknown"
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func loadState(currentHash: String) -> BinaryPermissionState {
        if let data = try? Data(contentsOf: binaryStateURL),
           let decoded = try? JSONDecoder().decode(BinaryPermissionState.self, from: data),
           decoded.execSHA256 == currentHash {
            return decoded
        }
        return BinaryPermissionState(
            execSHA256: currentHash,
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

    /// Runs once on startup:
    /// 1. Deduplicates LaunchServices registrations.
    /// 2. If the binary SHA-256 changed (app upgrade/reinstall with ad-hoc signing) AND macOS TCC
    ///    is rejecting the old CDHash entry, automatically deletes the stale TCC record ONCE before
    ///    any permission UI opens, preventing ghost "already-ON" switches and duplicate rows.
    public static func reconcileOnLaunch() {
        unregisterDuplicateAppBundles()

        let hash = currentExecutableSHA256()
        var state = loadState(currentHash: hash)
        guard !state.didCleanStaleTCC else { return }

        let hasScreen = CGPreflightScreenCaptureAccess()
        let hasAX = AXIsProcessTrusted()

        // Only reset invalidated services when upgrading from a previous install where binary hash changed
        let hadPriorInstall = FileManager.default.fileExists(atPath: binaryStateURL.path)
            || UserDefaults.standard.bool(forKey: "heydive_onboarding_completed")

        if hadPriorInstall {
            if !hasScreen {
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

    public static func hasScreenPermission(verifiedInSession: Bool = false) -> Bool {
        CGPreflightScreenCaptureAccess() || verifiedInSession
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func didUserSkipAccessibility() -> Bool {
        let state = loadState(currentHash: currentExecutableSHA256())
        return state.userSkippedAX
    }

    public static func markUserSkippedAccessibility() {
        var state = loadState(currentHash: currentExecutableSHA256())
        state.userSkippedAX = true
        saveState(state)
    }

    /// Needs guided card ONLY if API key, Screen Recording, or un-skipped Accessibility is missing.
    public static func needsPermissionGuide(screenVerified: Bool) -> Bool {
        if HeyDiveConfigStore.loadAPIKey().isEmpty { return true }
        if !hasScreenPermission(verifiedInSession: screenVerified) { return true }
        if !hasAccessibilityPermission() && !didUserSkipAccessibility() { return true }
        return false
    }

    /// Triggers native Screen Recording prompt at most ONCE for this binary;
    /// subsequent calls open System Settings directly without spamming duplicate system dialogs.
    public static func triggerScreenPermissionAction() {
        let hash = currentExecutableSHA256()
        var state = loadState(currentHash: hash)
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

    /// Triggers native Accessibility prompt at most ONCE for this binary;
    /// subsequent calls focus System Settings directly without spawning duplicate alert popups.
    public static func triggerAccessibilityPermissionAction() {
        let hash = currentExecutableSHA256()
        var state = loadState(currentHash: hash)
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

    /// Requests microphone access silently via native 1-click popup at most once if notDetermined.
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
        let hash = currentExecutableSHA256()
        var state = loadState(currentHash: hash)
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
