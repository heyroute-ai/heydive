import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import HeyDiveCore
import HeyDiveInputEngine

public final class OnboardingWizardWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var pollTimer: Timer?

    private var screenBadge: NSTextField!
    private var screenHelperRow: NSView!
    private var axBadge: NSTextField!
    private var micBadge: NSTextField!
    private var credBadge: NSTextField!

    private var credSummaryView: NSView!
    private var credHostLabel: NSTextField!
    private var credEditView: NSView!
    private var urlField: NSTextField!
    private var keyField: NSSecureTextField!

    private var finishBtn: NSButton!
    private var footerHint: NSTextField!

    private var isEditingCredentials = false
    private var connectOnFinish = false
    public var onComplete: ((Bool) -> Void)?
    public var isScreenCaptureVerified: (() -> Bool)?

    public override init() {
        super.init()
    }

    public static func needsInitialOnboarding(screenCaptureVerified: Bool) -> Bool {
        let hasKey = !HeyDiveConfigStore.loadAPIKey().isEmpty
        let hasScreen = CGPreflightScreenCaptureAccess() || screenCaptureVerified
        if !hasKey || !hasScreen {
            return true
        }
        let completedOnce = UserDefaults.standard.bool(forKey: "heydive_onboarding_completed")
        let hasAX = MacInputEngine.isAccessibilityTrusted(prompt: false)
        return !hasAX && !completedOnce
    }

    public func present(connectAfterFinish: Bool = false, forceEditCredentials: Bool = false) {
        connectOnFinish = connectAfterFinish
        if forceEditCredentials || HeyDiveConfigStore.loadAPIKey().isEmpty {
            isEditingCredentials = true
        }

        NSApp.setActivationPolicy(.regular)

        if window == nil {
            buildWindow()
        }
        syncCredentialFields()
        refreshStates()

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshStates()
        }
    }

    public func close() {
        pollTimer?.invalidate()
        pollTimer = nil
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    public func windowWillClose(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
        NSApp.setActivationPolicy(.accessory)
    }

    private func buildWindow() {
        let w: CGFloat = 520
        let h: CGFloat = 510
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "HeyDive 权限与接入配置"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.98)
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))

        let title = NSTextField(labelWithString: "准备就绪后，HeyDive 将化为极简悬浮胶囊")
        title.font = NSFont.systemFont(ofSize: 17, weight: .bold)
        title.textColor = .white
        title.frame = NSRect(x: 24, y: h - 52, width: w - 48, height: 24)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: "首次使用请确认以下系统授权与接入凭证；完成后日常使用不再展示此面板。")
        subtitle.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitle.textColor = NSColor.white.withAlphaComponent(0.62)
        subtitle.frame = NSRect(x: 24, y: h - 74, width: w - 48, height: 18)
        root.addSubview(subtitle)

        // Card 1: Screen Recording (y: 330, h: 98)
        let card1 = makeCard(frame: NSRect(x: 24, y: 330, width: w - 48, height: 98))
        let c1Title = makeCardTitle("1. 屏幕录制与画面感知", y: 66)
        screenBadge = makeBadge(x: 192, y: 67)
        let c1Desc = makeCardDesc("让 AI 实时看见桌面并绘制穿透指引（画板自身对录屏隐身）", y: 44, width: 340)
        let c1Btn = makeActionButton("前往设置", x: w - 48 - 96, y: 56, width: 82, action: #selector(onOpenScreenSettings))
        card1.addSubview(c1Title)
        card1.addSubview(screenBadge)
        card1.addSubview(c1Desc)
        card1.addSubview(c1Btn)

        screenHelperRow = NSView(frame: NSRect(x: 14, y: 8, width: w - 76, height: 28))
        let relaunchBtn = makeSubtleLinkButton("已勾选？点此立即重启生效", x: 0, width: 176, action: #selector(onRelaunchApp))
        let rebindScreenBtn = makeSubtleLinkButton("开关已开仍无效？刷新重绑", x: 184, width: 176, action: #selector(onResetAndOpenScreen))
        screenHelperRow.addSubview(relaunchBtn)
        screenHelperRow.addSubview(rebindScreenBtn)
        card1.addSubview(screenHelperRow)
        root.addSubview(card1)

        // Card 2: Accessibility (y: 232, h: 86)
        let card2 = makeCard(frame: NSRect(x: 24, y: 232, width: w - 48, height: 86))
        let c2Title = makeCardTitle("2. 辅助功能（键鼠协同）", y: 54)
        axBadge = makeBadge(x: 196, y: 55)
        let c2Desc = makeCardDesc("允许代劳点击与输入；你移动物理鼠标或按键时 AI 立即暂停礼让", y: 32, width: 345)
        let c2Btn = makeActionButton("前往设置", x: w - 48 - 96, y: 44, width: 82, action: #selector(onOpenAXSettings))
        let rebindAXBtn = makeSubtleLinkButton("开关已开仍无效？刷新重绑", x: 14, width: 176, action: #selector(onResetAndOpenAX))
        rebindAXBtn.frame.origin.y = 6
        card2.addSubview(c2Title)
        card2.addSubview(axBadge)
        card2.addSubview(c2Desc)
        card2.addSubview(c2Btn)
        card2.addSubview(rebindAXBtn)
        root.addSubview(card2)

        // Card 3: Microphone (y: 152, h: 68)
        let card3 = makeCard(frame: NSRect(x: 24, y: 152, width: w - 48, height: 68))
        let c3Title = makeCardTitle("3. 麦克风（实时语音）", y: 38)
        micBadge = makeBadge(x: 186, y: 39)
        let c3Desc = makeCardDesc("支持直接开口语音对话，通话中可随时在悬浮胶囊一键静音", y: 14, width: 345)
        let c3Btn = makeActionButton("授权麦克风", x: w - 48 - 96, y: 20, width: 82, action: #selector(onGrantMic))
        card3.addSubview(c3Title)
        card3.addSubview(micBadge)
        card3.addSubview(c3Desc)
        card3.addSubview(c3Btn)
        root.addSubview(card3)

        // Card 4: Service Credentials (y: 62, h: 78)
        let card4 = makeCard(frame: NSRect(x: 24, y: 62, width: w - 48, height: 78))
        let c4Title = makeCardTitle("4. 服务接入凭证", y: 48)
        credBadge = makeBadge(x: 144, y: 49)
        card4.addSubview(c4Title)
        card4.addSubview(credBadge)

        credSummaryView = NSView(frame: NSRect(x: 14, y: 10, width: w - 76, height: 32))
        credHostLabel = NSTextField(labelWithString: "")
        credHostLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        credHostLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        credHostLabel.frame = NSRect(x: 0, y: 6, width: 330, height: 18)
        let editCredBtn = makeActionButton("修改凭证", x: w - 76 - 82, y: 2, width: 82, action: #selector(onToggleEditCred))
        credSummaryView.addSubview(credHostLabel)
        credSummaryView.addSubview(editCredBtn)
        card4.addSubview(credSummaryView)

        credEditView = NSView(frame: NSRect(x: 14, y: 10, width: w - 76, height: 32))
        urlField = NSTextField(frame: NSRect(x: 0, y: 4, width: 176, height: 24))
        urlField.placeholderString = "https://heyroute.cn"
        urlField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        keyField = NSSecureTextField(frame: NSRect(x: 182, y: 4, width: 180, height: 24))
        keyField.placeholderString = "API Key (sk-...)"
        keyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let saveCredBtn = makeActionButton("保存", x: w - 76 - 72, y: 2, width: 72, action: #selector(onSaveCred))
        credEditView.addSubview(urlField)
        credEditView.addSubview(keyField)
        credEditView.addSubview(saveCredBtn)
        card4.addSubview(credEditView)
        root.addSubview(card4)

        // Bottom Footer
        footerHint = NSTextField(labelWithString: "")
        footerHint.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        footerHint.textColor = NSColor.white.withAlphaComponent(0.68)
        footerHint.frame = NSRect(x: 24, y: 20, width: 300, height: 18)
        root.addSubview(footerHint)

        finishBtn = NSButton(title: "进入极简胶囊", target: self, action: #selector(onFinish))
        finishBtn.bezelStyle = .rounded
        finishBtn.keyEquivalent = "\r"
        finishBtn.frame = NSRect(x: w - 24 - 156, y: 14, width: 156, height: 32)
        root.addSubview(finishBtn)

        win.contentView = root
        self.window = win
    }

    private func makeCard(frame: NSRect) -> NSView {
        let v = NSView(frame: frame)
        v.wantsLayer = true
        v.layer?.cornerRadius = 12
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        v.layer?.borderWidth = 1
        v.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        return v
    }

    private func makeCardTitle(_ text: String, y: CGFloat) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        lbl.textColor = .white
        lbl.frame = NSRect(x: 14, y: y, width: 185, height: 18)
        return lbl
    }

    private func makeCardDesc(_ text: String, y: CGFloat, width: CGFloat) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        lbl.textColor = NSColor.white.withAlphaComponent(0.58)
        lbl.frame = NSRect(x: 14, y: y, width: width, height: 16)
        return lbl
    }

    private func makeBadge(x: CGFloat, y: CGFloat) -> NSTextField {
        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        lbl.frame = NSRect(x: x, y: y, width: 110, height: 16)
        return lbl
    }

    private func makeActionButton(_ title: String, x: CGFloat, y: CGFloat, width: CGFloat, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        btn.frame = NSRect(x: x, y: y, width: width, height: 26)
        return btn
    }

    private func makeSubtleLinkButton(_ title: String, x: CGFloat, width: CGFloat, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.contentTintColor = NSColor(calibratedRed: 0.45, green: 0.78, blue: 0.99, alpha: 0.95)
        btn.alignment = .left
        btn.frame = NSRect(x: x, y: 4, width: width, height: 20)
        return btn
    }

    private func syncCredentialFields() {
        urlField?.stringValue = HeyDiveConfigStore.loadEndpoint()
        keyField?.stringValue = HeyDiveConfigStore.loadAPIKey()
    }

    public func refreshStates() {
        let hasScreen = CGPreflightScreenCaptureAccess() || (isScreenCaptureVerified?() ?? false)
        let hasAX = MacInputEngine.isAccessibilityTrusted(prompt: false)
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        let hasMic = (micAuth == .authorized)
        let savedEndpoint = HeyDiveConfigStore.loadEndpoint()
        let hasKey = !HeyDiveConfigStore.loadAPIKey().isEmpty

        let green = NSColor(calibratedRed: 0.24, green: 0.86, blue: 0.54, alpha: 1.0)
        let amber = NSColor(calibratedRed: 0.98, green: 0.74, blue: 0.24, alpha: 1.0)

        screenBadge?.stringValue = hasScreen ? "✓ 已开启" : "● 待开启"
        screenBadge?.textColor = hasScreen ? green : amber
        screenHelperRow?.isHidden = hasScreen

        axBadge?.stringValue = hasAX ? "✓ 已开启" : "● 待开启"
        axBadge?.textColor = hasAX ? green : amber

        switch micAuth {
        case .authorized:
            micBadge?.stringValue = "✓ 已开启"
            micBadge?.textColor = green
        case .denied, .restricted:
            micBadge?.stringValue = "● 已关闭 (可选)"
            micBadge?.textColor = amber
        default:
            micBadge?.stringValue = "● 待授权"
            micBadge?.textColor = amber
        }

        credBadge?.stringValue = hasKey ? "✓ 已配置" : "● 待填入令牌"
        credBadge?.textColor = hasKey ? green : amber
        credHostLabel?.stringValue = "当前线路: \(savedEndpoint) · 密钥已安全存储 (0600)"

        let showEdit = isEditingCredentials || !hasKey
        credSummaryView?.isHidden = showEdit
        credEditView?.isHidden = !showEdit

        if hasScreen && hasAX && hasKey {
            footerHint?.stringValue = hasMic ? "✓ 全部权限与凭证已就绪" : "✓ 核心权限已就绪（麦克风可按需开启）"
            footerHint?.textColor = green
            finishBtn?.title = connectOnFinish ? "完成并开始会话" : "进入极简胶囊"
        } else if !hasKey {
            footerHint?.stringValue = "请保存接入线路与 API Key"
            footerHint?.textColor = amber
            finishBtn?.title = "稍后配置，先看胶囊"
        } else if !hasScreen {
            footerHint?.stringValue = "开启「屏幕录制」并重启生效后即可开始会话"
            footerHint?.textColor = amber
            finishBtn?.title = "进入极简胶囊"
        } else {
            footerHint?.stringValue = "建议开启「辅助功能」以启用键鼠代劳协同"
            footerHint?.textColor = amber
            finishBtn?.title = connectOnFinish ? "仅画板语音开始" : "进入极简胶囊"
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func resetTCC(service: String) {
        HeyDiveLogger.info("permission.tcc_reset", fields: ["service": service])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", service, HeyDiveConfigStore.bundleIdentifier]
        try? proc.run()
        proc.waitUntilExit()
    }

    @objc private func onOpenScreenSettings() {
        HeyDiveLogger.info("permission.request_screen")
        _ = CGRequestScreenCaptureAccess()
        openPrivacyPane("Privacy_ScreenCapture")
        refreshStates()
    }

    @objc private func onResetAndOpenScreen() {
        resetTCC(service: "ScreenCapture")
        _ = CGRequestScreenCaptureAccess()
        openPrivacyPane("Privacy_ScreenCapture")
        refreshStates()
    }

    @objc private func onRelaunchApp() {
        let bundlePath = Bundle.main.bundleURL.path
        let targetApp = bundlePath.hasSuffix(".app") ? bundlePath : "/Applications/HeyDive.app"
        HeyDiveLogger.info("app.relaunch_for_screen_permission", fields: ["path": targetApp])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.35 && /usr/bin/open \"\(targetApp)\""]
        try? proc.run()
        NSApp.terminate(nil)
    }

    @objc private func onOpenAXSettings() {
        HeyDiveLogger.info("permission.request_accessibility")
        _ = MacInputEngine.isAccessibilityTrusted(prompt: true)
        openPrivacyPane("Privacy_Accessibility")
        refreshStates()
    }

    @objc private func onResetAndOpenAX() {
        resetTCC(service: "Accessibility")
        _ = MacInputEngine.isAccessibilityTrusted(prompt: true)
        openPrivacyPane("Privacy_Accessibility")
        refreshStates()
    }

    @objc private func onGrantMic() {
        let st = AVCaptureDevice.authorizationStatus(for: .audio)
        HeyDiveLogger.info("permission.request_microphone", fields: ["current_status": st.rawValue])
        if st == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refreshStates()
                }
            }
        } else {
            openPrivacyPane("Privacy_Microphone")
        }
    }

    @objc private func onToggleEditCred() {
        syncCredentialFields()
        isEditingCredentials = true
        refreshStates()
        window?.makeFirstResponder(keyField)
    }

    @objc private func onSaveCred() {
        let ep = HeyDiveConfigStore.normalizeEndpoint(urlField.stringValue)
        let key = HeyDiveConfigStore.normalizeKey(keyField.stringValue)
        urlField.stringValue = ep
        keyField.stringValue = key
        guard !key.isEmpty else {
            window?.makeFirstResponder(keyField)
            return
        }
        HeyDiveConfigStore.save(endpoint: ep, apiKey: key)
        HeyDiveLogger.info("config.saved", fields: ["endpoint": ep])
        isEditingCredentials = false
        refreshStates()
    }

    @objc private func onFinish() {
        if isEditingCredentials {
            let key = HeyDiveConfigStore.normalizeKey(keyField.stringValue)
            if !key.isEmpty {
                let ep = HeyDiveConfigStore.normalizeEndpoint(urlField.stringValue)
                HeyDiveConfigStore.save(endpoint: ep, apiKey: key)
                HeyDiveLogger.info("config.saved", fields: ["endpoint": ep])
                isEditingCredentials = false
            }
        }
        let hasReadyCore = !HeyDiveConfigStore.loadAPIKey().isEmpty
            && (CGPreflightScreenCaptureAccess() || (isScreenCaptureVerified?() ?? false))
        if hasReadyCore {
            UserDefaults.standard.set(true, forKey: "heydive_onboarding_completed")
        }
        let shouldConnect = connectOnFinish && hasReadyCore
        connectOnFinish = false
        close()
        onComplete?(shouldConnect)
    }
}
