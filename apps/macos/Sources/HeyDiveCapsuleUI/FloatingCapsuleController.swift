import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import HeyDiveCore
import HeyDiveInputEngine
import HeyDiveMediaTransport
import HeyDiveOverlayKit
import QuartzCore
import ScreenCaptureKit

public final class FloatingGlassPanel: NSPanel {
    public var allowKeyFocus = false
    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }
}

private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class CircleIconButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var bgAlpha: CGFloat = 0.11 { didSet { updateStyle() } }
    var bgTint: NSColor = .white { didSet { updateStyle() } }
    var iconTint: NSColor = .white { didSet { contentTintColor = iconTint } }

    init(frame: NSRect, symbol: String, tooltip: String, target: AnyObject?, action: Selector?) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        toolTip = tooltip
        self.target = target
        self.action = action
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = frame.height / 2
        setSymbol(symbol)
        updateStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ name: String, pointSize: CGFloat = 13, weight: NSFont.Weight = .semibold) {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        contentTintColor = iconTint
    }

    private func updateStyle() {
        layer?.backgroundColor = bgTint.withAlphaComponent(bgAlpha).cgColor
    }
}

public final class HeyDiveAppDelegate: NSObject, NSApplicationDelegate {
    private var overlayPanel: ClickThroughOverlayPanel!
    private var capsulePanel: FloatingGlassPanel!
    private var promptDrawerPanel: FloatingGlassPanel!
    private var wizardWindow: OnboardingWizardWindow!

    private let inputEngine = MacInputEngine()
    private let capturer = NativeScreenCapturer()
    private var transport: RealtimeWebRTCBridge!

    private var statusDotView: NSView!
    private var statusLabel: NSTextField!
    private var micBtn: CircleIconButton!
    private var textBtn: CircleIconButton!
    private var menuBtn: CircleIconButton!
    private var callBtn: NSButton!
    private var promptField: NSTextField!

    private var sessionTimer: Timer?
    private var sessionStartUptime: TimeInterval?
    private var toastUntilUptime: TimeInterval = 0
    private var toastGeneration: UInt64 = 0

    private var isConnected = false
    private var isConnecting = false
    private var isMicMuted = false
    private var allowInputControl = true
    private var guardHighRiskApps = true
    private var screenCaptureVerified = false
    private var activeSessionId = ""
    private var lastTotalBilledSec = 0
    private var lastEscTime: TimeInterval = 0

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        HeyDivePermissionManager.reconcileOnLaunch()
        setupMainMenu()

        let screen = NSScreen.main ?? NSScreen.screens[0]
        overlayPanel = ClickThroughOverlayPanel(screen: screen, excludeFromCapture: true)
        overlayPanel.orderFrontRegardless()

        inputEngine.startCourtesyMonitor()
        inputEngine.onCourtesyYield = { [weak self] _ in
            DispatchQueue.main.async {
                self?.showTemporaryStatus("礼让中", dotColor: NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.18, alpha: 1), duration: 1.4)
            }
        }
        inputEngine.onSafetyBlocked = { [weak self] appName in
            HeyDiveLogger.warn("safety.blocked_target", fields: ["app": appName])
            DispatchQueue.main.async {
                self?.showTemporaryStatus("安全拦截", dotColor: NSColor(calibratedRed: 0.98, green: 0.45, blue: 0.35, alpha: 1), duration: 2.0)
            }
        }

        transport = RealtimeWebRTCBridge(capturer: capturer)
        transport.onEvent = { [weak self] ev in
            self?.handleTransportEvent(ev)
        }

        wizardWindow = OnboardingWizardWindow()
        wizardWindow.anchorFrameProvider = { [weak self] in
            self?.capsulePanel?.frame
        }
        wizardWindow.isScreenCaptureVerified = { [weak self] in
            self?.screenCaptureVerified ?? false
        }
        wizardWindow.onComplete = { [weak self] shouldConnect in
            if shouldConnect {
                self?.startLiveSession()
            }
        }

        setupMinimalFloatingPill(screen: screen)
        setupPromptDrawer(screen: screen)
        setupEmergencyKillSwitches()

        HeyDiveLogger.info("app.launch", fields: [
            "version": HeyDiveConfigStore.version,
            "endpoint": HeyDiveConfigStore.loadEndpoint(),
            "has_key": !HeyDiveConfigStore.loadAPIKey().isEmpty,
            "screen_capture": HeyDivePermissionManager.hasScreenPermission(),
            "accessibility": HeyDivePermissionManager.hasAccessibilityPermission(),
            "microphone": AVCaptureDevice.authorizationStatus(for: .audio).rawValue
        ])

        if CommandLine.arguments.contains("--preview-canvas") {
            showCanvasReadyPreview(screen: screen)
        }

        let forceWizard = CommandLine.arguments.contains("--request-permissions")
            || CommandLine.arguments.contains("--onboarding")
        if forceWizard || HeyDivePermissionManager.needsPermissionGuide(screenVerified: screenCaptureVerified) {
            wizardWindow.present(connectAfterFinish: CommandLine.arguments.contains("--autoconnect"))
        } else if CommandLine.arguments.contains("--autoconnect") {
            scheduleAutoConnect(retriesRemaining: 12)
        }
    }

    private func showCanvasReadyPreview(screen: NSScreen) {
        let midX = screen.frame.midX
        let cyan = NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 0.95)
        overlayPanel.canvas.upsertCard(
            point: CGPoint(x: midX - 160, y: screen.visibleFrame.maxY - 120),
            text: "HeyDive 透明穿透画板已就绪",
            color: cyan,
            fontSize: 14,
            append: false
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self = self, self.overlayPanel.canvas.penStrokes.isEmpty else { return }
            self.overlayPanel.canvas.clearAll()
        }
    }

    private func scheduleAutoConnect(retriesRemaining: Int) {
        guard !isConnected && !isConnecting else { return }
        if transport.isEngineReady {
            onToggleConnect()
        } else if retriesRemaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.scheduleAutoConnect(retriesRemaining: retriesRemaining - 1)
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "权限与连接设置…", action: #selector(onOpenWizardMenu), keyEquivalent: ",")
        appMenu.addItem(withTitle: "查看本地会话日志…", action: #selector(onOpenLogsMenu), keyEquivalent: "l")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "紧急停止会话", action: #selector(onEmergencyStopMenu), keyEquivalent: ".")
        appMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 HeyDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Minimalist 264x44 Seamless Stadium Pill

    private func setupMinimalFloatingPill(screen: NSScreen) {
        let w: CGFloat = 264
        let h: CGFloat = 44
        let savedX = UserDefaults.standard.object(forKey: "heydive_pill_x") as? CGFloat
        let savedY = UserDefaults.standard.object(forKey: "heydive_pill_y") as? CGFloat
        let defaultX = screen.frame.midX - w / 2
        let defaultY = screen.visibleFrame.maxY - h - 10
        let x = savedX ?? defaultX
        let y = savedY ?? defaultY

        capsulePanel = FloatingGlassPanel(
            contentRect: NSRect(x: x, y: y, width: w, height: h),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        capsulePanel.isMovableByWindowBackground = true
        capsulePanel.becomesKeyOnlyIfNeeded = true
        capsulePanel.hidesOnDeactivate = false
        capsulePanel.isFloatingPanel = true
        capsulePanel.level = .statusBar
        capsulePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        capsulePanel.isOpaque = false
        capsulePanel.backgroundColor = .clear
        capsulePanel.hasShadow = true

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: capsulePanel,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            let origin = self.capsulePanel.frame.origin
            UserDefaults.standard.set(origin.x, forKey: "heydive_pill_x")
            UserDefaults.standard.set(origin.y, forKey: "heydive_pill_y")
            self.repositionPromptDrawer()
            self.wizardWindow?.repositionIfVisible()
        }

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = h / 2
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        // Left: Status Dot + Label / Timer
        statusDotView = NSView(frame: NSRect(x: 14, y: 18, width: 8, height: 8))
        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = 4
        statusDotView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.45).cgColor
        effect.addSubview(statusDotView)

        statusLabel = NSTextField(labelWithString: "HeyDive")
        statusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        statusLabel.frame = NSRect(x: 28, y: 12, width: 66, height: 18)
        effect.addSubview(statusLabel)

        // Icon 1: Microphone Mute / Unmute
        micBtn = CircleIconButton(
            frame: NSRect(x: 98, y: 7, width: 30, height: 30),
            symbol: "mic.fill",
            tooltip: "麦克风静音开关",
            target: self,
            action: #selector(onToggleMicMute)
        )
        effect.addSubview(micBtn)

        // Icon 2: Quick Text Input Drawer Toggle
        textBtn = CircleIconButton(
            frame: NSRect(x: 132, y: 7, width: 30, height: 30),
            symbol: "character.bubble",
            tooltip: "文字输入指令",
            target: self,
            action: #selector(onTogglePromptDrawer)
        )
        effect.addSubview(textBtn)

        // Icon 3: Compact Overflow Menu
        menuBtn = CircleIconButton(
            frame: NSRect(x: 166, y: 7, width: 30, height: 30),
            symbol: "ellipsis",
            tooltip: "更多选项与设置",
            target: self,
            action: #selector(onShowOverflowMenu)
        )
        effect.addSubview(menuBtn)

        // Primary Call / Hangup Pill Button
        callBtn = FirstClickButton(frame: NSRect(x: 202, y: 7, width: 54, height: 30))
        callBtn.isBordered = false
        callBtn.wantsLayer = true
        callBtn.layer?.cornerRadius = 15
        callBtn.target = self
        callBtn.action = #selector(onToggleConnect)
        effect.addSubview(callBtn)

        effect.addSubview(transport.webView)
        updateCallControlsVisual()

        capsulePanel.contentView = effect
        capsulePanel.orderFrontRegardless()
    }

    private func setupPromptDrawer(screen: NSScreen) {
        let w: CGFloat = 296
        let h: CGFloat = 38
        promptDrawerPanel = FloatingGlassPanel(
            contentRect: NSRect(x: screen.frame.midX - w / 2, y: screen.visibleFrame.maxY - 104, width: w, height: h),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        promptDrawerPanel.allowKeyFocus = true
        promptDrawerPanel.hidesOnDeactivate = false
        promptDrawerPanel.isFloatingPanel = true
        promptDrawerPanel.level = .statusBar
        promptDrawerPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        promptDrawerPanel.isOpaque = false
        promptDrawerPanel.backgroundColor = .clear
        promptDrawerPanel.hasShadow = true

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 19
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        promptField = NSTextField(frame: NSRect(x: 14, y: 8, width: w - 28, height: 22))
        promptField.isBordered = false
        promptField.drawsBackground = false
        promptField.focusRingType = .none
        promptField.textColor = .white
        promptField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        promptField.placeholderString = "输入指令回车发送 (Esc 收起)…"
        promptField.target = self
        promptField.action = #selector(onSubmitPromptField)
        effect.addSubview(promptField)

        promptDrawerPanel.contentView = effect
    }

    private func repositionPromptDrawer() {
        guard let pillFrame = capsulePanel?.frame, let drawer = promptDrawerPanel else { return }
        let dw = drawer.frame.width
        let dh = drawer.frame.height
        let nx = pillFrame.midX - dw / 2
        let ny = pillFrame.minY - dh - 8
        drawer.setFrameOrigin(NSPoint(x: nx, y: ny))
    }

    private func updateCallControlsVisual() {
        if isMicMuted {
            micBtn.setSymbol("mic.slash.fill")
            micBtn.bgTint = NSColor(calibratedRed: 0.96, green: 0.26, blue: 0.24, alpha: 1)
            micBtn.bgAlpha = 0.28
            micBtn.iconTint = NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.42, alpha: 1)
        } else {
            micBtn.setSymbol("mic.fill")
            micBtn.bgTint = .white
            micBtn.bgAlpha = 0.11
            micBtn.iconTint = .white
        }

        let active = isConnected || isConnecting
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        if active {
            callBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.94, green: 0.24, blue: 0.22, alpha: 0.95).cgColor
            callBtn.image = NSImage(systemSymbolName: "phone.down.fill", accessibilityDescription: "结束会话")?.withSymbolConfiguration(cfg)
            callBtn.contentTintColor = .white
            callBtn.title = ""
            callBtn.imagePosition = .imageOnly
            callBtn.toolTip = "结束实时协作 (⌘⇧. / 双击 Esc)"
        } else {
            callBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.15, green: 0.78, blue: 0.44, alpha: 0.94).cgColor
            callBtn.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "开始实时协作")?.withSymbolConfiguration(cfg)
            callBtn.contentTintColor = .white
            callBtn.title = ""
            callBtn.imagePosition = .imageOnly
            callBtn.toolTip = "开始实时协作"
        }
    }

    private func refreshRestingStatusDisplay() {
        if isConnected {
            let green = NSColor(calibratedRed: 0.20, green: 0.88, blue: 0.54, alpha: 1)
            statusDotView.layer?.backgroundColor = green.cgColor
            setDotBreathing(enabled: true, color: green)
            if let start = sessionStartUptime {
                let elapsed = max(0, Int(ProcessInfo.processInfo.systemUptime - start))
                statusLabel.stringValue = String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
            } else {
                statusLabel.stringValue = "00:00"
            }
        } else if isConnecting {
            let cyan = NSColor(calibratedRed: 0.25, green: 0.76, blue: 0.98, alpha: 1)
            statusDotView.layer?.backgroundColor = cyan.cgColor
            setDotBreathing(enabled: true, color: cyan)
            statusLabel.stringValue = "连接中…"
        } else {
            setDotBreathing(enabled: false, color: .white)
            statusDotView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.45).cgColor
            statusLabel.stringValue = "HeyDive"
        }
    }

    private func setDotBreathing(enabled: Bool, color: NSColor) {
        guard let layer = statusDotView.layer else { return }
        if enabled {
            layer.shadowColor = color.cgColor
            layer.shadowRadius = 5
            layer.shadowOpacity = 0.85
            layer.shadowOffset = .zero
            if layer.animation(forKey: "heydive_breathe") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1.0
                anim.toValue = 0.42
                anim.duration = 1.15
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(anim, forKey: "heydive_breathe")
            }
        } else {
            layer.removeAnimation(forKey: "heydive_breathe")
            layer.shadowOpacity = 0
            layer.opacity = 1.0
        }
    }

    private func showTemporaryStatus(_ text: String, dotColor: NSColor, duration: TimeInterval = 1.6) {
        toastGeneration &+= 1
        let gen = toastGeneration
        toastUntilUptime = ProcessInfo.processInfo.systemUptime + duration
        statusDotView.layer?.backgroundColor = dotColor.cgColor
        statusLabel.stringValue = text
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak self] in
            guard let self = self, self.toastGeneration == gen else { return }
            self.toastUntilUptime = 0
            self.refreshRestingStatusDisplay()
        }
    }

    private func startSessionTimer() {
        if sessionStartUptime == nil {
            sessionStartUptime = ProcessInfo.processInfo.systemUptime
        }
        sessionTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard ProcessInfo.processInfo.systemUptime >= self.toastUntilUptime else { return }
            self.refreshRestingStatusDisplay()
        }
        RunLoop.main.add(timer, forMode: .common)
        sessionTimer = timer
        toastUntilUptime = 0
        refreshRestingStatusDisplay()
    }

    private func stopSessionTimer() {
        sessionTimer?.invalidate()
        sessionTimer = nil
        sessionStartUptime = nil
    }

    // MARK: - Actions & Menu

    @objc private func onToggleMicMute() {
        isMicMuted.toggle()
        transport.setMicMuted(isMicMuted)
        updateCallControlsVisual()
        HeyDiveLogger.info("audio.mic_mute_toggled", fields: ["muted": isMicMuted])
        showTemporaryStatus(
            isMicMuted ? "已静音" : "麦克风开",
            dotColor: isMicMuted
                ? NSColor(calibratedRed: 0.96, green: 0.35, blue: 0.32, alpha: 1)
                : NSColor(calibratedRed: 0.20, green: 0.88, blue: 0.54, alpha: 1),
            duration: 1.2
        )
    }

    @objc private func onTogglePromptDrawer() {
        if promptDrawerPanel.isVisible {
            hidePromptDrawer()
        } else {
            repositionPromptDrawer()
            promptDrawerPanel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            promptDrawerPanel.makeFirstResponder(promptField)
            textBtn.bgAlpha = 0.26
        }
    }

    private func hidePromptDrawer() {
        promptDrawerPanel.orderOut(nil)
        textBtn.bgAlpha = 0.11
    }

    @objc private func onSubmitPromptField() {
        let text = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        promptField.stringValue = ""
        hidePromptDrawer()
        guard !text.isEmpty else { return }
        if isConnected {
            HeyDiveLogger.info("input.text_sent", fields: ["chars": text.count])
            transport.sendText(text)
        } else {
            showTemporaryStatus("请先开始", dotColor: NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.18, alpha: 1))
        }
    }

    @objc private func onShowOverflowMenu() {
        let menu = NSMenu()

        let inputItem = NSMenuItem(title: "允许键鼠协同操作", action: #selector(onToggleAllowInputMenu), keyEquivalent: "")
        inputItem.target = self
        inputItem.state = allowInputControl ? .on : .off
        menu.addItem(inputItem)

        let safetyItem = NSMenuItem(title: "终端与密码框安全护栏", action: #selector(onToggleSafetyMenu), keyEquivalent: "")
        safetyItem.target = self
        safetyItem.state = guardHighRiskApps ? .on : .off
        menu.addItem(safetyItem)

        let clearItem = NSMenuItem(title: "清空屏幕画板标注", action: #selector(onClearCanvas), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let permItem = NSMenuItem(title: "系统权限检查与引导…", action: #selector(onOpenWizardMenu), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        let credItem = NSMenuItem(title: "连接线路与密钥设置…", action: #selector(onOpenCredentialsMenu), keyEquivalent: "")
        credItem.target = self
        menu.addItem(credItem)

        let logItem = NSMenuItem(title: "查看本地会话日志…", action: #selector(onOpenLogsMenu), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        if isConnected || isConnecting {
            let stopItem = NSMenuItem(title: "结束当前会话 (⌘⇧.)", action: #selector(onEmergencyStopMenu), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
        }

        let quitItem = NSMenuItem(title: "退出 HeyDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        let pt = NSPoint(x: 0, y: -6)
        menu.popUp(positioning: nil, at: pt, in: menuBtn)
    }

    @objc private func onToggleAllowInputMenu() {
        allowInputControl.toggle()
        HeyDiveLogger.info("policy.allow_input_toggled", fields: ["enabled": allowInputControl])
    }

    @objc private func onToggleSafetyMenu() {
        guardHighRiskApps.toggle()
        inputEngine.courtesyPolicy.guardHighRiskApps = guardHighRiskApps
        HeyDiveLogger.info("policy.high_risk_guard_toggled", fields: ["enabled": guardHighRiskApps])
    }

    @objc private func onOpenWizardMenu() {
        wizardWindow.present(connectAfterFinish: false, forceEditCredentials: false, manualInspection: true)
    }

    @objc private func onOpenCredentialsMenu() {
        wizardWindow.present(connectAfterFinish: false, forceEditCredentials: true, manualInspection: false)
    }

    @objc private func onOpenLogsMenu() {
        HeyDiveLogger.info("logs.opened_by_user")
        let logURL = HeyDiveLogger.logFileURL
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.open(logURL)
        } else {
            NSWorkspace.shared.open(HeyDiveLogger.logsDirURL)
        }
    }

    @objc private func onClearCanvas() {
        overlayPanel.canvas.clearAll()
    }

    @objc private func onEmergencyStopMenu() {
        emergencyStop(reason: "user_stop")
    }

    private func setupEmergencyKillSwitches() {
        let handler: (NSEvent) -> Void = { [weak self] ev in
            guard let self = self else { return }
            let mods = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if ev.keyCode == 47 && mods.contains([.command, .shift]) {
                DispatchQueue.main.async { self.emergencyStop(reason: "hotkey_cmd_shift_period") }
                return
            }
            if ev.keyCode == 53 {
                if self.promptDrawerPanel?.isVisible == true {
                    DispatchQueue.main.async { self.hidePromptDrawer() }
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastEscTime < 0.45 && (self.isConnected || self.isConnecting) {
                    DispatchQueue.main.async { self.emergencyStop(reason: "double_esc") }
                }
                self.lastEscTime = now
            }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handler(ev)
            return ev
        }
    }

    // MARK: - Session Lifecycle

    @objc private func onToggleConnect() {
        if isConnected || isConnecting {
            emergencyStop(reason: "pill_hangup")
            return
        }
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        let hasScreen = HeyDivePermissionManager.hasScreenPermission(verifiedInSession: screenCaptureVerified)
        if apiKey.isEmpty || !hasScreen {
            HeyDiveLogger.info("session.connect_gated_by_onboarding", fields: [
                "has_key": !apiKey.isEmpty,
                "has_screen": hasScreen
            ])
            wizardWindow.present(connectAfterFinish: true, forceEditCredentials: apiKey.isEmpty)
            return
        }
        startLiveSession()
    }

    private func startLiveSession() {
        guard !isConnected && !isConnecting else { return }
        guard transport.isEngineReady else {
            showTemporaryStatus("稍候重试", dotColor: NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.18, alpha: 1))
            return
        }

        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        guard !apiKey.isEmpty else {
            wizardWindow.present(connectAfterFinish: true, forceEditCredentials: true)
            return
        }

        isConnecting = true
        toastUntilUptime = 0
        updateCallControlsVisual()
        refreshRestingStatusDisplay()

        HeyDiveLogger.info("session.connecting", fields: [
            "endpoint": baseUrl,
            "mic_muted": isMicMuted
        ])

        Task {
            do {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                }
                let canUseMic = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
                try await capturer.startCapture()
                await MainActor.run {
                    self.screenCaptureVerified = true
                    self.transport.connect(
                        baseUrl: baseUrl,
                        apiKey: apiKey,
                        enableMic: canUseMic,
                        muted: self.isMicMuted,
                        effort: "low",
                        width: self.capturer.captureWidth,
                        height: self.capturer.captureHeight
                    )
                }
            } catch {
                HeyDiveLogger.error("session.capture_failed", fields: ["error": error.localizedDescription])
                await MainActor.run {
                    self.isConnecting = false
                    self.isConnected = false
                    self.updateCallControlsVisual()
                    self.refreshRestingStatusDisplay()
                    self.wizardWindow.present(connectAfterFinish: true)
                }
            }
        }
    }

    public func emergencyStop(reason: String = "manual") {
        let elapsed = sessionStartUptime.map { max(0, Int(ProcessInfo.processInfo.systemUptime - $0)) } ?? 0
        HeyDiveLogger.info("session.stopping", fields: [
            "reason": reason,
            "session_id": activeSessionId,
            "elapsed_sec": elapsed,
            "last_total_billed_sec": lastTotalBilledSec
        ])
        inputEngine.releaseAll()
        overlayPanel.canvas.clearImmediately()
        stopSessionTimer()
        Task { await capturer.stopCapture() }

        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        transport.disconnect(baseUrl: baseUrl, apiKey: apiKey)

        isConnecting = false
        isConnected = false
        updateCallControlsVisual()
        refreshRestingStatusDisplay()
    }

    private func handleTransportEvent(_ event: RealtimeTransportEvent) {
        switch event {
        case let .status(text):
            if isConnecting {
                statusLabel.stringValue = String(text.prefix(6))
            }
        case let .iceStateChanged(state):
            HeyDiveLogger.info("session.ice_state", fields: [
                "session_id": activeSessionId,
                "state": state
            ])
            if state == "connected" || state == "completed" {
                if !isConnected {
                    isConnecting = false
                    isConnected = true
                    updateCallControlsVisual()
                    startSessionTimer()
                }
            } else if state == "failed" {
                showTemporaryStatus("连接断开", dotColor: NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.26, alpha: 1))
                emergencyStop(reason: "ice_failed")
            }
        case let .sessionCreated(sessionId, heartbeatSec, initialBilledSec):
            activeSessionId = sessionId
            lastTotalBilledSec = initialBilledSec
            HeyDiveLogger.info("session.created", fields: [
                "session_id": sessionId,
                "heartbeat_sec": heartbeatSec,
                "initial_billed_sec": initialBilledSec
            ])
        case let .heartbeat(sessionId, deltaSec, totalBilledSec, statusCode):
            lastTotalBilledSec = totalBilledSec
            HeyDiveLogger.info("session.heartbeat", fields: [
                "session_id": sessionId,
                "delta_sec": deltaSec,
                "total_billed_sec": totalBilledSec,
                "http_status": statusCode
            ])
        case .ready:
            HeyDiveLogger.info("session.ready", fields: ["session_id": activeSessionId])
            if !isConnected {
                isConnecting = false
                isConnected = true
                updateCallControlsVisual()
                startSessionTimer()
            }
        case let .disconnected(sessionId, totalBilledSec):
            if !sessionId.isEmpty {
                HeyDiveLogger.info("session.hangup_settled", fields: [
                    "session_id": sessionId,
                    "total_billed_sec": totalBilledSec
                ])
            }
            activeSessionId = ""
            lastTotalBilledSec = 0
            inputEngine.releaseAll()
            stopSessionTimer()
            Task { await capturer.stopCapture() }
            isConnecting = false
            isConnected = false
            updateCallControlsVisual()
            refreshRestingStatusDisplay()
        case let .error(msg):
            HeyDiveLogger.error("session.error", fields: [
                "session_id": activeSessionId,
                "message": msg
            ])
            showTemporaryStatus("连接异常", dotColor: NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.26, alpha: 1), duration: 2.8)
        case let .commands(updates, vw, vh, baseUs):
            let allowInput = allowInputControl
            let canvasRef = overlayPanel.canvas
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                guard let self = self else { return }
                var results: [[String: Any]] = []
                var cmdTypes: [String] = []
                var okCount = 0
                var shouldHangup = false
                for u in updates {
                    guard let cid = u["command_id"] as? String,
                          let cmd = u["command"] as? [String: Any] else { continue }
                    let ctype = (cmd["type"] as? String) ?? ""
                    cmdTypes.append(ctype)
                    if ctype == "computer.hangup" || ctype == "computer.stop" {
                        shouldHangup = true
                        okCount += 1
                        results.append(["command_id": cid, "status": "succeeded", "timestamp": baseUs])
                        break
                    }
                    var ok = true
                    if MacInputEngine.isCanvasCommandType(ctype) {
                        DispatchQueue.main.sync {
                            ok = self.inputEngine.executeCanvasCommand(cmd: cmd, vw: vw, vh: vh, overlay: canvasRef)
                        }
                    } else {
                        ok = self.inputEngine.executeInputCommand(cmd: cmd, vw: vw, vh: vh, overlay: canvasRef, allowInput: allowInput)
                    }
                    if ok { okCount += 1 }
                    var item: [String: Any] = [
                        "command_id": cid,
                        "status": ok ? "succeeded" : "failed",
                        "timestamp": baseUs
                    ]
                    if !ok { item["code"] = "execution_failed" }
                    results.append(item)
                }
                HeyDiveLogger.info("session.commands", fields: [
                    "session_id": self.activeSessionId,
                    "count": results.count,
                    "ok": okCount,
                    "types": cmdTypes.joined(separator: ",")
                ])
                let held = self.inputEngine.activeModifiersList
                DispatchQueue.main.async {
                    self.transport.acknowledgeCommands(results: results, heldModifiers: held)
                    if shouldHangup { self.emergencyStop(reason: "remote_hangup") }
                }
            }
        }
    }
}
