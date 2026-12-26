import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import HeyDiveCore
import HeyDiveInputEngine
import HeyDiveMediaTransport
import HeyDiveOverlayKit
import ScreenCaptureKit

public final class FloatingGlassPanel: NSPanel {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }
}

public final class HeyDiveAppDelegate: NSObject, NSApplicationDelegate {
    private var overlayPanel: ClickThroughOverlayPanel!
    private var capsulePanel: FloatingGlassPanel!
    private let inputEngine = MacInputEngine()
    private let capturer = NativeScreenCapturer()
    private var transport: RealtimeWebRTCBridge!

    private var statusLabel: NSTextField!
    private var promptField: NSTextField!
    private var connectBtn: NSButton!
    private var controlToggle: NSButton!
    private var safetyToggle: NSButton!
    private var micToggle: NSButton!
    private var urlField: NSTextField!
    private var keyField: NSSecureTextField!

    private var btnPermScreen: NSButton!
    private var btnPermAX: NSButton!
    private var btnPermMic: NSButton!
    private var permTimer: Timer?

    private var isConnected = false
    private var screenCaptureVerified = false
    private var didResetStaleScreenTCC = false
    private var didResetStaleAXTCC = false
    private var lastEscTime: TimeInterval = 0

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMainMenu()

        let screen = NSScreen.main ?? NSScreen.screens[0]
        overlayPanel = ClickThroughOverlayPanel(screen: screen, excludeFromCapture: true)
        overlayPanel.orderFrontRegardless()

        inputEngine.startCourtesyMonitor()
        inputEngine.onCourtesyYield = { [weak self] secs in
            DispatchQueue.main.async {
                self?.statusLabel.stringValue = String(format: "礼让用户操作 (%.1fs)…", secs)
            }
        }
        inputEngine.onSafetyBlocked = { [weak self] appName in
            DispatchQueue.main.async {
                self?.statusLabel.stringValue = "安全护栏已拦截: \(appName)"
            }
        }

        transport = RealtimeWebRTCBridge(capturer: capturer)
        transport.onEvent = { [weak self] ev in
            self?.handleTransportEvent(ev)
        }

        setupFloatingCapsule(screen: screen)
        setupEmergencyKillSwitches()
        refreshPermissionBadges()
        permTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionBadges()
        }
        NSApp.activate(ignoringOtherApps: true)

        if CommandLine.arguments.contains("--preview-canvas") || CommandLine.arguments.contains("--autoconnect") {
            showCanvasReadyPreview(screen: screen)
        }
        if CommandLine.arguments.contains("--request-permissions") {
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            if !MacInputEngine.isAccessibilityTrusted(prompt: false) {
                _ = MacInputEngine.isAccessibilityTrusted(prompt: true)
            }
            refreshPermissionBadges()
        }
        if CommandLine.arguments.contains("--autoconnect") {
            scheduleAutoConnect(retriesRemaining: 12)
        }
    }

    private func showCanvasReadyPreview(screen: NSScreen) {
        let midX = screen.frame.midX
        let arrowFrom = CGPoint(x: midX, y: 206)
        let arrowTo = CGPoint(x: midX, y: 156)
        let cyan = NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 0.95)
        overlayPanel.canvas.addShape(
            OverlayShape(kind: .line(from: arrowFrom, to: arrowTo, arrowHead: true), color: cyan, lineWidth: 3.2)
        )
        overlayPanel.canvas.upsertCard(
            point: CGPoint(x: midX - 210, y: 214),
            text: "HeyDive 全屏透明穿透画板已激活 — 鼠标可直接穿透此处点击任意底层窗口",
            color: cyan,
            fontSize: 16,
            append: false
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self = self, self.overlayPanel.canvas.penStrokes.isEmpty else { return }
            self.overlayPanel.canvas.clearAll()
        }
    }

    private func scheduleAutoConnect(retriesRemaining: Int) {
        guard !isConnected else { return }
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
        appMenu.addItem(withTitle: "紧急停止会话", action: #selector(onEmergencyStopMenu), keyEquivalent: ".")
        appMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 HeyDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupFloatingCapsule(screen: NSScreen) {
        let w: CGFloat = 748
        let h: CGFloat = 134
        let x = screen.frame.midX - w / 2
        let y = screen.visibleFrame.maxY - h - 14

        capsulePanel = FloatingGlassPanel(
            contentRect: NSRect(x: x, y: y, width: w, height: h),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        capsulePanel.titleVisibility = .hidden
        capsulePanel.titlebarAppearsTransparent = true
        capsulePanel.isMovableByWindowBackground = true
        capsulePanel.hidesOnDeactivate = false
        capsulePanel.isFloatingPanel = true
        capsulePanel.becomesKeyOnlyIfNeeded = false
        capsulePanel.level = .floating
        capsulePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        capsulePanel.isOpaque = false
        capsulePanel.backgroundColor = .clear

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 18
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor

        let savedUrl = HeyDiveConfigStore.loadEndpoint()
        let savedKey = HeyDiveConfigStore.loadAPIKey()

        // Row 1: Brand + Status + Prompt + Connect + Clear Canvas
        let brand = NSTextField(labelWithString: "HeyDive")
        brand.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        brand.textColor = .white
        brand.frame = NSRect(x: 16, y: 94, width: 74, height: 22)
        effect.addSubview(brand)

        let initStatus = savedKey.isEmpty ? "请填入令牌后点连接" : "就绪 (⌘⇧. 或双击 Esc 急停)"
        statusLabel = NSTextField(labelWithString: initStatus)
        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = NSColor(calibratedRed: 0.52, green: 0.86, blue: 0.99, alpha: 1)
        statusLabel.frame = NSRect(x: 92, y: 94, width: 220, height: 20)
        effect.addSubview(statusLabel)

        promptField = NSTextField(frame: NSRect(x: 316, y: 92, width: 266, height: 26))
        promptField.placeholderString = "输入任务回车，或连接后直接开口说话…"
        promptField.target = self
        promptField.action = #selector(onSendPrompt)
        effect.addSubview(promptField)

        connectBtn = NSButton(title: "连接", target: self, action: #selector(onToggleConnect))
        connectBtn.bezelStyle = .rounded
        connectBtn.frame = NSRect(x: 588, y: 91, width: 72, height: 28)
        effect.addSubview(connectBtn)

        let clearBtn = NSButton(title: "清画板", target: self, action: #selector(onClearCanvas))
        clearBtn.bezelStyle = .rounded
        clearBtn.frame = NSRect(x: 664, y: 91, width: 68, height: 28)
        effect.addSubview(clearBtn)

        // Row 2: Gateway URL + API Key + Mic + Control + High-Risk Safety Guard
        urlField = NSTextField(frame: NSRect(x: 16, y: 52, width: 222, height: 24))
        urlField.placeholderString = "网关地址 (如 https://heyroute.cn)"
        urlField.stringValue = savedUrl
        urlField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        effect.addSubview(urlField)

        keyField = NSSecureTextField(frame: NSRect(x: 246, y: 52, width: 178, height: 24))
        keyField.placeholderString = "API Key (sk-...)"
        keyField.stringValue = savedKey
        keyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        effect.addSubview(keyField)

        micToggle = NSButton(checkboxWithTitle: "语音", target: nil, action: nil)
        micToggle.state = .on
        micToggle.frame = NSRect(x: 434, y: 54, width: 58, height: 20)
        effect.addSubview(micToggle)

        controlToggle = NSButton(checkboxWithTitle: "允许键鼠", target: nil, action: nil)
        controlToggle.state = .on
        controlToggle.frame = NSRect(x: 498, y: 54, width: 88, height: 20)
        effect.addSubview(controlToggle)

        safetyToggle = NSButton(checkboxWithTitle: "终端/密码保护", target: self, action: #selector(onSafetyToggleChanged))
        safetyToggle.state = .on
        safetyToggle.frame = NSRect(x: 592, y: 54, width: 140, height: 20)
        effect.addSubview(safetyToggle)

        // Row 3: 3 One-Click System Permission Buttons
        let permHint = NSTextField(labelWithString: "系统权限 (点击一键跳转授权 HeyDive):")
        permHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        permHint.textColor = NSColor.white.withAlphaComponent(0.65)
        permHint.frame = NSRect(x: 16, y: 15, width: 222, height: 18)
        effect.addSubview(permHint)

        btnPermScreen = NSButton(title: "1. 屏幕录制", target: self, action: #selector(onGrantScreen))
        btnPermScreen.bezelStyle = .rounded
        btnPermScreen.frame = NSRect(x: 244, y: 10, width: 156, height: 28)
        effect.addSubview(btnPermScreen)

        btnPermAX = NSButton(title: "2. 辅助功能(键鼠)", target: self, action: #selector(onGrantAX))
        btnPermAX.bezelStyle = .rounded
        btnPermAX.frame = NSRect(x: 408, y: 10, width: 172, height: 28)
        effect.addSubview(btnPermAX)

        btnPermMic = NSButton(title: "3. 麦克风", target: self, action: #selector(onGrantMic))
        btnPermMic.bezelStyle = .rounded
        btnPermMic.frame = NSRect(x: 588, y: 10, width: 144, height: 28)
        effect.addSubview(btnPermMic)

        effect.addSubview(transport.webView)

        capsulePanel.contentView = effect
        capsulePanel.makeKeyAndOrderFront(nil)
    }

    @objc private func onSafetyToggleChanged() {
        inputEngine.courtesyPolicy.guardHighRiskApps = (safetyToggle.state == .on)
    }

    @objc private func onEmergencyStopMenu() {
        emergencyStop()
    }

    private func setupEmergencyKillSwitches() {
        let handler: (NSEvent) -> Void = { [weak self] ev in
            guard let self = self else { return }
            // Cmd + Shift + Period (keyCode 47)
            let mods = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if ev.keyCode == 47 && mods.contains([.command, .shift]) {
                DispatchQueue.main.async { self.emergencyStop() }
                return
            }
            // Double Esc (keyCode 53 within 450ms)
            if ev.keyCode == 53 {
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastEscTime < 0.45 {
                    DispatchQueue.main.async { self.emergencyStop() }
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

    private func refreshPermissionBadges() {
        let hasScreen = CGPreflightScreenCaptureAccess() || screenCaptureVerified
        let hasAX = MacInputEngine.isAccessibilityTrusted(prompt: false)
        let hasMic = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)

        btnPermScreen.title = hasScreen ? "✓ 屏幕录制已开" : "① 点此开屏幕录制"
        btnPermAX.title = hasAX ? "✓ 键鼠控制已就绪" : "② 点此开辅助(键鼠)"
        btnPermMic.title = hasMic ? "✓ 麦克风已开" : "③ 点此开麦克风"
    }

    private func openSystemPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
        let appURL = Bundle.main.bundleURL.path.hasSuffix(".app")
            ? Bundle.main.bundleURL
            : URL(fileURLWithPath: "/Applications/HeyDive.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([appURL])
        }
    }

    private func resetStaleTCCEntry(service: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", service, HeyDiveConfigStore.bundleIdentifier]
        try? proc.run()
        proc.waitUntilExit()
    }

    @objc private func onGrantScreen() {
        if !CGPreflightScreenCaptureAccess() {
            if !didResetStaleScreenTCC {
                didResetStaleScreenTCC = true
                resetStaleTCCEntry(service: "ScreenCapture")
            }
            _ = CGRequestScreenCaptureAccess()
            openSystemPrivacy("Privacy_ScreenCapture")
            statusLabel.stringValue = "请在屏幕录制中勾选 HeyDive"
        } else {
            statusLabel.stringValue = "屏幕录制已就绪 ✓"
        }
        refreshPermissionBadges()
    }

    @objc private func onGrantAX() {
        if !MacInputEngine.isAccessibilityTrusted(prompt: false) {
            if !didResetStaleAXTCC {
                didResetStaleAXTCC = true
                resetStaleTCCEntry(service: "Accessibility")
            }
            _ = MacInputEngine.isAccessibilityTrusted(prompt: true)
            openSystemPrivacy("Privacy_Accessibility")
            statusLabel.stringValue = "请在辅助功能中勾选 HeyDive"
        } else {
            statusLabel.stringValue = "辅助功能已就绪 ✓"
        }
        refreshPermissionBadges()
    }

    @objc private func onGrantMic() {
        let st = AVCaptureDevice.authorizationStatus(for: .audio)
        if st == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.statusLabel.stringValue = granted ? "麦克风已就绪 ✓" : "麦克风未授权"
                    self?.refreshPermissionBadges()
                }
            }
        } else if st != .authorized {
            openSystemPrivacy("Privacy_Microphone")
            statusLabel.stringValue = "请在麦克风中勾选 HeyDive"
        } else {
            statusLabel.stringValue = "麦克风已就绪 ✓"
        }
    }

    @objc private func onClearCanvas() {
        overlayPanel.canvas.clearAll()
    }

    @objc private func onSendPrompt() {
        let text = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard isConnected else {
            statusLabel.stringValue = "请先点击「连接」开启会话"
            return
        }
        transport.sendText(text)
        promptField.stringValue = ""
    }

    @objc private func onToggleConnect() {
        if isConnected {
            emergencyStop()
            return
        }
        guard transport.isEngineReady else {
            statusLabel.stringValue = "传输层初始化中，请重试"
            return
        }

        let rawUrl = urlField.stringValue
        var rawKey = keyField.stringValue
        if rawKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawKey = HeyDiveConfigStore.loadAPIKey()
            if !rawKey.isEmpty { keyField.stringValue = rawKey }
        }
        let baseUrl = HeyDiveConfigStore.normalizeEndpoint(rawUrl)
        let apiKey = HeyDiveConfigStore.normalizeKey(rawKey)
        urlField.stringValue = baseUrl
        keyField.stringValue = apiKey

        guard !apiKey.isEmpty else {
            statusLabel.stringValue = "请先填入 sk-... 令牌"
            capsulePanel.makeFirstResponder(keyField)
            return
        }

        HeyDiveConfigStore.save(endpoint: baseUrl, apiKey: apiKey)

        connectBtn.title = "断开"
        isConnected = true
        statusLabel.stringValue = "启动原生录屏…"

        let useMic = (micToggle.state == .on)
        Task {
            do {
                if useMic && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                }
                try await capturer.startCapture()
                await MainActor.run {
                    self.screenCaptureVerified = true
                    self.refreshPermissionBadges()
                    self.statusLabel.stringValue = "连接网关中…"
                    self.transport.connect(
                        baseUrl: baseUrl,
                        apiKey: apiKey,
                        enableMic: useMic,
                        effort: "low",
                        width: self.capturer.captureWidth,
                        height: self.capturer.captureHeight
                    )
                }
            } catch {
                await MainActor.run {
                    self.statusLabel.stringValue = "录屏失败: 请开启录屏权限"
                    self.isConnected = false
                    self.connectBtn.title = "连接"
                    self.openSystemPrivacy("Privacy_ScreenCapture")
                }
            }
        }
    }

    public func emergencyStop() {
        inputEngine.releaseAll()
        overlayPanel.canvas.clearAll()
        Task { await capturer.stopCapture() }
        let baseUrl = HeyDiveConfigStore.normalizeEndpoint(urlField.stringValue)
        let apiKey = HeyDiveConfigStore.normalizeKey(keyField.stringValue)
        transport.disconnect(baseUrl: baseUrl, apiKey: apiKey)
        isConnected = false
        connectBtn.title = "连接"
        statusLabel.stringValue = "已断开 (就绪)"
    }

    private func handleTransportEvent(_ event: RealtimeTransportEvent) {
        switch event {
        case let .status(text):
            statusLabel.stringValue = text
        case let .iceStateChanged(state):
            if state == "connected" || state == "completed" {
                statusLabel.stringValue = "WebRTC 已连通"
            } else if state == "failed" {
                statusLabel.stringValue = "媒体通道连接失败，请重试"
            }
        case .ready:
            statusLabel.stringValue = "HeyDive 实时协作中 ●"
        case .disconnected:
            inputEngine.releaseAll()
            Task { await capturer.stopCapture() }
            isConnected = false
            connectBtn.title = "连接"
            statusLabel.stringValue = "已断开"
        case let .error(msg):
            statusLabel.stringValue = String(msg.prefix(30))
        case let .commands(updates, vw, vh, baseUs):
            let allowInput = (controlToggle.state == .on)
            let canvasRef = overlayPanel.canvas
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                guard let self = self else { return }
                var results: [[String: Any]] = []
                var shouldHangup = false
                for u in updates {
                    guard let cid = u["command_id"] as? String,
                          let cmd = u["command"] as? [String: Any] else { continue }
                    let ctype = (cmd["type"] as? String) ?? ""
                    if ctype == "computer.hangup" || ctype == "computer.stop" {
                        shouldHangup = true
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
                    var item: [String: Any] = [
                        "command_id": cid,
                        "status": ok ? "succeeded" : "failed",
                        "timestamp": baseUs
                    ]
                    if !ok { item["code"] = "execution_failed" }
                    results.append(item)
                }
                let held = self.inputEngine.activeModifiersList
                DispatchQueue.main.async {
                    self.transport.acknowledgeCommands(results: results, heldModifiers: held)
                    if shouldHangup { self.emergencyStop() }
                }
            }
        }
    }
}
