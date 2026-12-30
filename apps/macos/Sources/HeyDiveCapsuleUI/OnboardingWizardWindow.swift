import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import HeyDiveCore
import HeyDiveInputEngine

public final class OnboardingWizardWindow: NSObject, NSWindowDelegate {
    private enum ActiveStep: Equatable {
        case signIn
        case credentials
        case screenRecording
        case accessibility
        case statusOverview
    }

    private var panel: FloatingStepPanel?
    private var pollTimer: Timer?

    private var stepBadgeLabel: NSTextField!
    private var titleLabel: NSTextField!
    private var bodyLabel: NSTextField!
    private var closeBtn: NSButton!

    private var actionContainer: NSView!
    private var primaryBtn: NSButton!
    private var secondaryBtn: NSButton!

    private var credContainer: NSView!
    private var urlField: NSTextField!
    private var keyField: NSSecureTextField!
    private var saveCredBtn: NSButton!

    private var currentStep: ActiveStep?
    private var waitingForScreenToggle = false
    private var lastScreenProbeUptime: TimeInterval = 0
    private var waitingForAXToggle = false
    private var forceCredentialsMode = false
    private var enterKeyManually = false
    private var login: BrowserLogin?
    private var loginError = ""
    private var manualInspectionMode = false
    private var connectOnFinish = false
    private var isAutoClosing = false

    public var anchorFrameProvider: (() -> NSRect?)?
    public var isScreenCaptureVerified: (() -> Bool)?
    public var onComplete: ((Bool) -> Void)?
    public var onSwitchToVoiceMode: (() -> Void)?
    public var onSkipAccessibility: (() -> Void)?

    public override init() {
        super.init()
    }

    public func present(
        connectAfterFinish: Bool = false,
        forceEditCredentials: Bool = false,
        manualInspection: Bool = false
    ) {
        isAutoClosing = false
        connectOnFinish = connectAfterFinish
        forceCredentialsMode = forceEditCredentials
        manualInspectionMode = manualInspection
        enterKeyManually = false
        loginError = ""

        if panel == nil {
            buildPanel()
        }
        syncCredentialFields()
        currentStep = nil
        evaluateAndRenderStep()
        positionBelowCapsule()

        panel?.allowKeyFocus = false
        panel?.orderFrontRegardless()

        startPolling()
    }

    public func repositionIfVisible() {
        guard panel?.isVisible == true else { return }
        positionBelowCapsule()
    }

    public func close() {
        stopPolling()
        stopLogin()
        waitingForScreenToggle = false
        waitingForAXToggle = false
        forceCredentialsMode = false
        manualInspectionMode = false
        panel?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.tickPermissionCheck()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func positionBelowCapsule() {
        guard let panel = panel else { return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let pw = panel.frame.width
        let ph = panel.frame.height
        if let anchor = anchorFrameProvider?() {
            let x = max(16, min(screen.frame.maxX - pw - 16, anchor.midX - pw / 2))
            let y = max(24, anchor.minY - ph - 10)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            let x = screen.frame.midX - pw / 2
            let y = screen.visibleFrame.maxY - ph - 68
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    private func buildPanel() {
        let w: CGFloat = 392
        let h: CGFloat = 196
        let p = FloatingStepPanel(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isMovableByWindowBackground = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.delegate = self

        let effect = FrostedGlassView(frame: NSRect(x: 0, y: 0, width: w, height: h), cornerRadius: 18)

        stepBadgeLabel = NSTextField(labelWithString: "")
        stepBadgeLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        stepBadgeLabel.textColor = NSColor(calibratedRed: 0.35, green: 0.82, blue: 0.98, alpha: 1)
        stepBadgeLabel.frame = NSRect(x: 20, y: h - 34, width: w - 68, height: 16)
        effect.addSubview(stepBadgeLabel)

        closeBtn = ImmediateStepButton(frame: NSRect(x: w - 38, y: h - 38, width: 24, height: 24))
        closeBtn.isBordered = false
        let xCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")?.withSymbolConfiguration(xCfg)
        closeBtn.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        closeBtn.target = self
        closeBtn.action = #selector(onCloseClicked)
        effect.addSubview(closeBtn)

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.frame = NSRect(x: 20, y: h - 62, width: w - 40, height: 22)
        effect.addSubview(titleLabel)

        bodyLabel = NSTextField(wrappingLabelWithString: "")
        bodyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        bodyLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        bodyLabel.frame = NSRect(x: 20, y: h - 114, width: w - 40, height: 46)
        effect.addSubview(bodyLabel)

        // Standard 1-Step Action Container
        actionContainer = NSView(frame: NSRect(x: 20, y: 16, width: w - 40, height: 56))
        primaryBtn = ImmediateStepButton(frame: NSRect(x: 0, y: 22, width: w - 40, height: 32))
        primaryBtn.isBordered = false
        primaryBtn.wantsLayer = true
        primaryBtn.layer?.cornerRadius = 10
        primaryBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.76, blue: 0.46, alpha: 0.95).cgColor
        primaryBtn.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        primaryBtn.contentTintColor = .white
        primaryBtn.target = self
        primaryBtn.action = #selector(onPrimaryAction)
        actionContainer.addSubview(primaryBtn)

        secondaryBtn = ImmediateStepButton(frame: NSRect(x: 0, y: 0, width: w - 40, height: 18))
        secondaryBtn.isBordered = false
        secondaryBtn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        secondaryBtn.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        secondaryBtn.target = self
        secondaryBtn.action = #selector(onSecondaryAction)
        actionContainer.addSubview(secondaryBtn)
        effect.addSubview(actionContainer)

        // Credentials Container (hidden unless needed)
        credContainer = NSView(frame: NSRect(x: 20, y: 14, width: w - 40, height: 70))
        urlField = NSTextField(frame: NSRect(x: 0, y: 40, width: w - 40, height: 24))
        urlField.placeholderString = "网关地址 (如 https://heyroute.cn)"
        urlField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        credContainer.addSubview(urlField)

        keyField = NSSecureTextField(frame: NSRect(x: 0, y: 8, width: w - 122, height: 24))
        keyField.placeholderString = "API Key (sk-...)"
        keyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        credContainer.addSubview(keyField)

        saveCredBtn = ImmediateStepButton(frame: NSRect(x: w - 114, y: 7, width: 74, height: 26))
        saveCredBtn.bezelStyle = .rounded
        saveCredBtn.title = "保存"
        saveCredBtn.target = self
        saveCredBtn.action = #selector(onSaveCredentials)
        credContainer.addSubview(saveCredBtn)
        effect.addSubview(credContainer)

        p.contentView = effect
        self.panel = p
    }

    private func setPrimaryButtonTitle(_ text: String, green: Bool = true) {
        let color = green
            ? NSColor(calibratedRed: 0.16, green: 0.76, blue: 0.46, alpha: 0.95)
            : NSColor(calibratedRed: 0.22, green: 0.56, blue: 0.96, alpha: 0.95)
        primaryBtn.layer?.backgroundColor = color.cgColor
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )
        primaryBtn.attributedTitle = attr
    }

    private func syncCredentialFields() {
        urlField?.stringValue = HeyDiveConfigStore.loadEndpoint()
        keyField?.stringValue = HeyDiveConfigStore.loadAPIKey()
    }

    private func tickPermissionCheck() {
        guard !isAutoClosing else { return }

        if currentStep == .screenRecording {
            // Only probe via fresh LaunchServices subprocess AFTER user clicked authorize, at gentle 1.1s cadence
            if waitingForScreenToggle {
                if HeyDivePermissionManager.consumeScreenProbeMarker() {
                    triggerAutoRelaunchAfterScreenGranted()
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastScreenProbeUptime >= 1.1 {
                    lastScreenProbeUptime = now
                    HeyDivePermissionManager.launchAsyncScreenProbe()
                }
            }
            return
        }

        if currentStep == .accessibility {
            if HeyDivePermissionManager.hasAccessibilityPermission() {
                evaluateAndRenderStep()
            }
            return
        }
    }

    private func triggerAutoRelaunchAfterScreenGranted() {
        guard !isAutoClosing else { return }
        isAutoClosing = true
        stopPolling()
        HeyDiveLogger.info("permission.screen_auto_detected_relaunching")

        credContainer.isHidden = true
        actionContainer.isHidden = true
        stepBadgeLabel.stringValue = "✓ 屏幕录制已开启"
        stepBadgeLabel.textColor = NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.56, alpha: 1)
        titleLabel.stringValue = "已检测到录屏授权，正在自动继续…"
        bodyLabel.stringValue = "无需手动重启，正在为您无缝切换到下一步。"

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            self?.relaunchAppForScreenPermission()
        }
    }

    private func evaluateAndRenderStep() {
        let hasKey = !HeyDiveConfigStore.loadAPIKey().isEmpty
        let hasScreen = HeyDivePermissionManager.hasScreenPermission(verifiedInSession: isScreenCaptureVerified?() ?? false)
        let hasAX = HeyDivePermissionManager.hasAccessibilityPermission()
        let skippedAX = HeyDivePermissionManager.didUserSkipAccessibility()

        if forceCredentialsMode || !hasKey {
            renderStep(enterKeyManually ? .credentials : .signIn)
            return
        }

        if !hasScreen {
            renderStep(.screenRecording)
            return
        }

        if !hasAX && (!skippedAX || manualInspectionMode) {
            renderStep(.accessibility)
            return
        }

        // All required permissions are granted!
        if manualInspectionMode {
            renderStep(.statusOverview)
        } else {
            triggerAutoCompleteAndDismiss()
        }
    }

    private func renderStep(_ step: ActiveStep) {
        currentStep = step
        switch step {
        case .signIn:
            credContainer.isHidden = true
            actionContainer.isHidden = false
            stepBadgeLabel.stringValue = "登录"
            stepBadgeLabel.textColor = NSColor(calibratedRed: 0.35, green: 0.82, blue: 0.98, alpha: 1)
            if login != nil {
                titleLabel.stringValue = "请在浏览器里点「允许并登录」"
                bodyLabel.stringValue = "确认后这里会自动继续，不用复制任何内容。"
                setPrimaryButtonTitle("重新打开浏览器", green: false)
                secondaryBtn.title = "取消"
            } else {
                titleLabel.stringValue = "登录后即可开始使用"
                bodyLabel.stringValue = loginError.isEmpty ? "会打开浏览器，用你的 HeyRoute 账户确认一次。没有账户可以当场注册。" : loginError
                setPrimaryButtonTitle(loginError.isEmpty ? "用浏览器登录" : "重新登录", green: true)
                secondaryBtn.title = "手动填写 API Key…"
            }

        case .credentials:
            credContainer.isHidden = false
            actionContainer.isHidden = true
            stepBadgeLabel.stringValue = "接入设置"
            stepBadgeLabel.textColor = NSColor(calibratedRed: 0.35, green: 0.82, blue: 0.98, alpha: 1)
            titleLabel.stringValue = "配置线路地址与 API Key"
            bodyLabel.stringValue = "密钥将以 0600 权限安全存储在本地，日常极简胶囊中不再外露。"

        case .screenRecording:
            credContainer.isHidden = true
            actionContainer.isHidden = false
            stepBadgeLabel.stringValue = "首次授权 · 第 1 步（共 2 步）"
            stepBadgeLabel.textColor = NSColor(calibratedRed: 0.35, green: 0.82, blue: 0.98, alpha: 1)
            titleLabel.stringValue = "开启屏幕录制权限"
            if waitingForScreenToggle {
                bodyLabel.stringValue = "请在系统设置中打开 HeyDive 开关——开启后将自动检测并无缝进入下一步，无需手动重启。"
                setPrimaryButtonTitle("打开屏幕录制设置页", green: false)
                secondaryBtn.title = "已开启未自动跳转？点此立即生效"
            } else {
                bodyLabel.stringValue = "让 HeyDive 实时看见桌面并在透明穿透画板上绘制引导（只需授权一次）。"
                setPrimaryButtonTitle("一键请求屏幕录制授权", green: true)
                secondaryBtn.title = "仅用纯语音对话（免录屏权限）"
            }

        case .accessibility:
            credContainer.isHidden = true
            actionContainer.isHidden = false
            stepBadgeLabel.stringValue = "首次授权 · 第 2 步（共 2 步）"
            stepBadgeLabel.textColor = NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.56, alpha: 1)
            titleLabel.stringValue = "开启辅助功能（键鼠协同）"
            if waitingForAXToggle {
                bodyLabel.stringValue = "请在「辅助功能」中打开 HeyDive 开关——开启瞬间本窗口将自动消失，无需返回点击。"
                setPrimaryButtonTitle("打开辅助功能设置页", green: false)
                secondaryBtn.title = "仅使用语音与画板，跳过键鼠控制"
            } else {
                bodyLabel.stringValue = "允许代劳点击与输入；当你移动物理鼠标或敲击键盘时 AI 会立即暂停礼让。"
                setPrimaryButtonTitle("一键请求辅助功能授权", green: true)
                secondaryBtn.title = "仅使用语音与画板，跳过键鼠控制"
            }

        case .statusOverview:
            credContainer.isHidden = true
            actionContainer.isHidden = false
            let micOK = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
            stepBadgeLabel.stringValue = "✓ 系统权限状态正常"
            stepBadgeLabel.textColor = NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.56, alpha: 1)
            titleLabel.stringValue = "所有核心权限均已就绪"
            bodyLabel.stringValue = "屏幕录制：已开启 ✓   辅助功能：已开启 ✓   麦克风：\(micOK ? "已开启 ✓" : "首次通话时自动询问")"
            setPrimaryButtonTitle("完成并收起", green: true)
            secondaryBtn.title = "重新登录或更换 API Key…"
        }
    }

    private func triggerAutoCompleteAndDismiss() {
        guard !isAutoClosing else { return }
        isAutoClosing = true
        stopPolling()

        UserDefaults.standard.set(true, forKey: "heydive_onboarding_completed")
        HeyDivePermissionManager.requestMicrophoneIfNeeded()

        credContainer.isHidden = true
        actionContainer.isHidden = true
        stepBadgeLabel.stringValue = "✓ 授权全部完成"
        stepBadgeLabel.textColor = NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.56, alpha: 1)
        titleLabel.stringValue = "已就绪，正在进入极简胶囊…"
        bodyLabel.stringValue = "后续启动将直接运行顶部极简胶囊，不再弹出此卡片。"

        let shouldConnect = connectOnFinish
        connectOnFinish = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self] in
            self?.close()
            self?.onComplete?(shouldConnect)
        }
    }

    // MARK: - Button Handlers

    @objc private func onCloseClicked() {
        connectOnFinish = false
        close()
    }

    @objc private func onSaveCredentials() {
        let ep = HeyDiveConfigStore.normalizeEndpoint(urlField.stringValue)
        let key = HeyDiveConfigStore.normalizeKey(keyField.stringValue)
        urlField.stringValue = ep
        keyField.stringValue = key
        guard !key.isEmpty else {
            panel?.makeFirstResponder(keyField)
            return
        }
        HeyDiveConfigStore.save(endpoint: ep, apiKey: key)
        HeyDiveLogger.info("config.saved", fields: ["endpoint": ep])
        forceCredentialsMode = false
        panel?.allowKeyFocus = false
        NSApp.setActivationPolicy(.accessory)
        evaluateAndRenderStep()
    }

    @objc private func onPrimaryAction() {
        guard let step = currentStep else { return }
        switch step {
        case .signIn:
            startLogin()

        case .credentials:
            onSaveCredentials()

        case .screenRecording:
            if waitingForScreenToggle {
                HeyDivePermissionManager.openPrivacyPane("Privacy_ScreenCapture")
            } else {
                waitingForScreenToggle = true
                lastScreenProbeUptime = ProcessInfo.processInfo.systemUptime
                HeyDivePermissionManager.clearScreenProbeMarker()
                HeyDivePermissionManager.triggerScreenPermissionAction()
                renderStep(.screenRecording)
            }

        case .accessibility:
            waitingForAXToggle = true
            HeyDivePermissionManager.triggerAccessibilityPermissionAction()
            renderStep(.accessibility)

        case .statusOverview:
            let shouldConnect = connectOnFinish
            connectOnFinish = false
            close()
            onComplete?(shouldConnect)
        }
    }

    @objc private func onSecondaryAction() {
        guard let step = currentStep else { return }
        switch step {
        case .signIn:
            if login != nil {
                stopLogin()
                renderStep(.signIn)
            } else {
                showKeyForm()
            }

        case .credentials:
            close()

        case .screenRecording:
            if waitingForScreenToggle {
                relaunchAppForScreenPermission()
            } else {
                manualInspectionMode = false
                onSwitchToVoiceMode?()
                triggerAutoCompleteAndDismiss()
            }

        case .accessibility:
            HeyDivePermissionManager.markUserSkippedAccessibility()
            onSkipAccessibility?()
            manualInspectionMode = false
            triggerAutoCompleteAndDismiss()

        case .statusOverview:
            manualInspectionMode = false
            forceCredentialsMode = true
            enterKeyManually = false
            renderStep(.signIn)
        }
    }

    // MARK: - Browser sign-in

    private func startLogin() {
        if let url = login?.url {
            NSWorkspace.shared.open(url)
            return
        }
        loginError = ""
        let login = BrowserLogin(
            site: HeyDiveConfigStore.loadSite(),
            device: Host.current().localizedName ?? "Mac"
        )
        let started = login.start { [weak self, weak login] outcome in
            guard let self, let login, self.login === login else { return }
            self.login = nil
            self.finishLogin(outcome)
        }
        if started, let url = login.url, NSWorkspace.shared.open(url) {
            self.login = login
            HeyDiveLogger.info("login.browser_opened")
        } else {
            login.cancel()
            loginError = "没能打开浏览器，请重试，或手动填写 API Key。"
        }
        renderStep(.signIn)
    }

    private func stopLogin() {
        let current = login
        login = nil
        current?.cancel()
    }

    private func finishLogin(_ outcome: BrowserLogin.Outcome) {
        switch outcome {
        case let .success(apiKey):
            HeyDiveConfigStore.saveSignedInKey(apiKey)
            HeyDiveLogger.info("login.succeeded")
            forceCredentialsMode = false
            evaluateAndRenderStep()
        case .cancelled:
            HeyDiveLogger.info("login.cancelled")
            renderStep(.signIn)
        case let .failed(message):
            HeyDiveLogger.error("login.failed", fields: ["message": message])
            loginError = message
            renderStep(.signIn)
        }
    }

    private func showKeyForm() {
        enterKeyManually = true
        syncCredentialFields()
        NSApp.setActivationPolicy(.regular)
        panel?.allowKeyFocus = true
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        renderStep(.credentials)
    }

    private func relaunchAppForScreenPermission() {
        let bundlePath = Bundle.main.bundleURL.path
        let targetApp = bundlePath.hasSuffix(".app") ? bundlePath : "/Applications/HeyDive.app"
        HeyDiveLogger.info("app.relaunch_for_screen_permission", fields: ["path": targetApp])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.25 && /usr/bin/open \"\(targetApp)\""]
        try? proc.run()
        NSApp.terminate(nil)
    }
}

private final class FloatingStepPanel: NSPanel {
    var allowKeyFocus = false
    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { false }
}

private final class ImmediateStepButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
