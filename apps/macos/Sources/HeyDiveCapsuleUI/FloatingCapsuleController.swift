import AppKit
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import HeyDiveCore
import HeyDiveInputEngine
import HeyDiveMediaTransport
import HeyDiveOverlayKit
import QuartzCore
import ScreenCaptureKit
import SwiftUI

public final class FloatingGlassPanel: NSPanel {
    public var allowKeyFocus = false
    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }
}

private final class DraggableIslandHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

public final class HeyDiveAppDelegate: NSObject, NSApplicationDelegate {
    private var overlayPanel: ClickThroughOverlayPanel!
    private var capsulePanel: FloatingGlassPanel!
    private var islandHostingView: DraggableIslandHostingView<DynamicIslandView>!
    private let islandVM = HeyDiveIslandViewModel()
    private var promptDrawerPanel: FloatingGlassPanel!
    private var captionStripPanel: LiveCaptionStripPanel!
    private var globalHotKey = GlobalHotKeyMonitor()
    private var dragMonitor: Any?
    private var outsideClickMonitor: Any?
    private var wizardWindow: OnboardingWizardWindow!

    private let inputEngine = MacInputEngine()
    private let capturer = NativeScreenCapturer()
    private let dictationRecorder = VoiceDictationRecorder()
    private let transcriptCommitter = OrderedTranscriptCommitter()
    private var transport: RealtimeWebRTCBridge!
    private var promptField: NSTextField!
    private var dictationKeyDownAt: TimeInterval = 0
    private var dictationTimer: Timer?
    private var dictationStartUptime: TimeInterval?
    private var dictationOriginBundleId: String?
    private var dictationSessionGen: UInt64 = 0
    private var dictationHadProgressiveChunks = false

    private var pillCenterX: CGFloat = 0
    private var pillTopY: CGFloat = 0
    private var isProgrammaticStageResize = false
    private var stageCollapseWorkItem: DispatchWorkItem?
    private var dragDownScreenPoint: NSPoint?
    private var dragDownEvent: NSEvent?
    private var isDraggingPanel = false

    private var sessionTimer: Timer?
    private var sessionStartUptime: TimeInterval?
    private var readyWatchdogItem: DispatchWorkItem?
    private var iceDisconnectGraceItem: DispatchWorkItem?
    private var terminateTimeoutItem: DispatchWorkItem?
    private var toastClearWorkItem: DispatchWorkItem?
    private var signalSources: [DispatchSourceSignal] = []
    private var sleepObserver: NSObjectProtocol?
    private var toastGeneration: UInt64 = 0

    private lazy var updater = UpdateController(
        vm: islandVM,
        isBusy: { [weak self] in
            guard let self = self else { return true }
            return self.isConnected || self.isConnecting || self.islandVM.isDictationBusy
        },
        toast: { [weak self] in self?.showTemporaryStatus($0, duration: $1) }
    )

    private var isConnected = false
    private var isConnecting = false
    private var currentMode: HeyDiveSessionMode = HeyDiveConfigStore.loadMode()
    private var selectedVoice: String = HeyDiveConfigStore.loadVoice()
    private var previewingVoice: String?
    private var captionsEnabled: Bool = HeyDiveConfigStore.loadCaptionsEnabled()
    private var globalHotkeyEnabled: Bool = HeyDiveConfigStore.loadGlobalHotkeyEnabled()
    private var readySeen = false
    private var pendingTerminate = false
    private var terminateReplied = false
    private var connectAttemptSeq: UInt64 = 0
    private var isMicMuted = false
    private var allowInputControl = true
    private let commandSequencer = CommandSequencer()
    private var guardHighRiskApps = true
    private var screenCaptureVerified = false
    private var activeSessionId = ""
    private var lastTotalBilledSec = 0
    private var lastEscTime: TimeInterval = 0

    private let topStagePad: CGFloat = 10

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        HeyDivePermissionManager.reconcileOnLaunch()
        setupMainMenu()

        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            HeyDiveLogger.error("app.no_screen_available")
            return
        }
        overlayPanel = ClickThroughOverlayPanel(screen: screen, excludeFromCapture: true)
        overlayPanel.orderFrontRegardless()

        capturer.onStreamStopped = { [weak self] err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                HeyDiveLogger.error("capture.stopped_with_error", fields: ["error": err.localizedDescription])
                if self.isConnected || self.isConnecting {
                    self.emergencyStop(reason: "screen_capture_stopped")
                    self.showTemporaryStatus("录屏中断", duration: 2.4)
                }
            }
        }

        inputEngine.startCourtesyMonitor()
        inputEngine.onCourtesyYield = { [weak self] _ in
            DispatchQueue.main.async {
                self?.showTemporaryStatus("礼让中", duration: 1.4)
            }
        }
        inputEngine.onSafetyBlocked = { [weak self] appName in
            HeyDiveLogger.warn("safety.blocked_target", fields: ["app": appName])
            DispatchQueue.main.async {
                self?.showTemporaryStatus("安全拦截", duration: 1.8)
            }
        }

        transport = RealtimeWebRTCBridge(capturer: capturer)
        transport.onEvent = { [weak self] ev in
            self?.handleTransportEvent(ev)
        }
        dictationRecorder.onAudioLevel = { [weak self] lvl in
            guard let self = self, self.islandVM.isDictating else { return }
            self.islandVM.audioLevel = Double(lvl)
        }
        dictationRecorder.onProgressiveChunkReady = { [weak self] wavData, dur in
            guard let self = self, self.islandVM.isDictating else { return }
            self.dictationHadProgressiveChunks = true
            self.submitDictationChunk(
                generation: self.dictationSessionGen,
                wavData: wavData,
                durationSec: dur,
                isFinalChunk: false
            )
        }

        wizardWindow = OnboardingWizardWindow()
        wizardWindow.anchorFrameProvider = { [weak self] in
            self?.currentVisibleIslandFrame()
        }
        wizardWindow.isScreenCaptureVerified = { [weak self] in
            self?.screenCaptureVerified ?? false
        }
        wizardWindow.onComplete = { [weak self] shouldConnect in
            if shouldConnect {
                self?.startLiveSession()
            }
        }
        wizardWindow.onSwitchToVoiceMode = { [weak self] in
            self?.switchSessionMode(.voice)
        }
        wizardWindow.onSkipAccessibility = { [weak self] in
            guard let self = self else { return }
            self.allowInputControl = false
            self.islandVM.allowInputControl = false
        }
        if HeyDivePermissionManager.didUserSkipAccessibility() && !HeyDivePermissionManager.hasAccessibilityPermission() {
            allowInputControl = false
        }

        configureIslandViewModel()
        setupUnifiedDynamicIsland(screen: screen)
        setupPromptDrawer(screen: screen)
        captionStripPanel = LiveCaptionStripPanel()
        setupEmergencyKillSwitches()
        setupGlobalHotkey()
        setupDragAndClickMonitors()
        setupLifecycleObservers()

        HeyDiveLogger.info("app.launch", fields: [
            "version": HeyDiveConfigStore.version,
            "endpoint": HeyDiveConfigStore.loadEndpoint(),
            "has_key": !HeyDiveConfigStore.loadAPIKey().isEmpty,
            "screen_capture": HeyDivePermissionManager.hasScreenPermission(),
            "accessibility": HeyDivePermissionManager.hasAccessibilityPermission(),
            "microphone": AVCaptureDevice.authorizationStatus(for: .audio).rawValue
        ])

        updater.start()

        if CommandLine.arguments.contains("--preview-canvas") {
            showCanvasReadyPreview(screen: screen)
        }

        let forceWizard = CommandLine.arguments.contains("--request-permissions")
            || CommandLine.arguments.contains("--onboarding")
        let needsGuide = currentMode != .screen
            ? HeyDiveConfigStore.loadAPIKey().isEmpty
            : HeyDivePermissionManager.needsPermissionGuide(screenVerified: screenCaptureVerified)
        if forceWizard || needsGuide {
            wizardWindow.present(connectAfterFinish: CommandLine.arguments.contains("--autoconnect"))
        } else if CommandLine.arguments.contains("--autoconnect") {
            scheduleAutoConnect(retriesRemaining: 12)
        }
        scheduleVoicePrewarm(delay: 0.45)
        if currentMode == .voice && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    private func configureIslandViewModel() {
        syncViewModelFromState()
        islandVM.onToggleExpand = { [weak self] in self?.toggleExpandedPanel() }
        islandVM.onSelectMode = { [weak self] mode in self?.switchSessionMode(mode) }
        islandVM.onPrimaryAction = { [weak self] in self?.handlePrimaryIdleAction() }
        islandVM.onToggleVisionLens = { [weak self] in self?.onToggleVisionLens() }
        islandVM.onToggleDictation = { [weak self] in self?.toggleVoiceDictation() }
        islandVM.onCancelDictation = { [weak self] in self?.cancelVoiceDictation() }
        islandVM.onCopyLastDictation = { [weak self] in self?.copyLastDictation() }
        islandVM.onRequestAccessibility = { [weak self] in
            HeyDivePermissionManager.triggerAccessibilityPermissionAction()
            self?.showTemporaryStatus("请勾选辅助", duration: 1.6)
        }
        islandVM.onToggleConnect = { [weak self] in self?.onToggleConnect() }
        islandVM.onToggleMicMute = { [weak self] in self?.onToggleMicMute() }
        islandVM.onTogglePromptDrawer = { [weak self] in self?.onTogglePromptDrawer() }
        islandVM.onSelectVoice = { [weak self] voiceId in self?.selectVoice(voiceId) }
        islandVM.onPreviewVoice = { [weak self] voiceId in self?.previewVoice(voiceId) }
        islandVM.onToggleCaptions = { [weak self] on in self?.setCaptionsEnabled(on) }
        islandVM.onToggleHotkey = { [weak self] on in self?.setGlobalHotkeyEnabled(on) }
        islandVM.onToggleInputControl = { [weak self] on in self?.setInputControlEnabled(on) }
        islandVM.onToggleHighRiskGuard = { [weak self] on in self?.setHighRiskGuardEnabled(on) }
        islandVM.onWizard = { [weak self] in
            self?.collapseExpandedPanel()
            self?.onOpenWizardMenu()
        }
        islandVM.onResetPosition = { [weak self] in self?.resetCapsulePosition() }
        islandVM.onOpenLogs = { [weak self] in
            self?.collapseExpandedPanel()
            self?.onOpenLogsMenu()
        }
        islandVM.onUpdate = { [weak self] in
            self?.collapseExpandedPanel()
            self?.updater.updateNow()
        }
        islandVM.onQuit = { [weak self] in
            self?.collapseExpandedPanel()
            NSApp.terminate(nil)
        }
    }

    private func syncViewModelFromState() {
        islandVM.mode = currentMode
        islandVM.selectedVoice = selectedVoice
        islandVM.previewingVoice = previewingVoice
        islandVM.captionsEnabled = captionsEnabled
        islandVM.globalHotkeyEnabled = globalHotkeyEnabled
        islandVM.allowInputControl = allowInputControl
        islandVM.guardHighRiskApps = guardHighRiskApps
        islandVM.isConnecting = isConnecting
        islandVM.isConnected = isConnected
        islandVM.isMicMuted = isMicMuted
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 HeyDive…", action: #selector(onShowAboutMenu), keyEquivalent: "")
        appMenu.addItem(.separator())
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

    // MARK: - Unified SwiftUI Dynamic Island on Fixed Top-Anchored Transparent Stage

    private func stageSize(expanded: Bool, active: Bool) -> NSSize {
        if expanded { return NSSize(width: 352, height: 424) }
        if active { return NSSize(width: 306, height: 76) }
        return NSSize(width: 248, height: 76)
    }

    private func currentVisibleIslandFrame() -> NSRect {
        let w: CGFloat = islandVM.isExpanded ? 312 : (islandVM.isActive ? 268 : 178)
        let h: CGFloat = islandVM.isExpanded
            ? (currentMode == .dictate ? 226 : (currentMode == .screen ? 382 : 344))
            : 40
        return NSRect(x: round(pillCenterX - w * 0.5), y: round(pillTopY - h), width: w, height: h)
    }

    private func setupUnifiedDynamicIsland(screen: NSScreen) {
        let sz = stageSize(expanded: false, active: false)
        if let savedCenterX = UserDefaults.standard.object(forKey: "heydive_pill_center_x") as? CGFloat {
            pillCenterX = savedCenterX
        } else if let legacyX = UserDefaults.standard.object(forKey: "heydive_pill_x") as? CGFloat {
            pillCenterX = legacyX + 96
        } else {
            pillCenterX = screen.frame.midX
        }
        if let savedTopY = UserDefaults.standard.object(forKey: "heydive_pill_top_y") as? CGFloat {
            pillTopY = savedTopY
        } else if let legacyY = UserDefaults.standard.object(forKey: "heydive_pill_y") as? CGFloat {
            pillTopY = legacyY + 40
        } else {
            pillTopY = screen.visibleFrame.maxY - 10
        }

        let initialRect = stageFrame(size: sz)
        capsulePanel = FloatingGlassPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        capsulePanel.isMovableByWindowBackground = false
        capsulePanel.becomesKeyOnlyIfNeeded = true
        capsulePanel.hidesOnDeactivate = false
        capsulePanel.isFloatingPanel = true
        capsulePanel.level = .statusBar
        capsulePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        capsulePanel.isOpaque = false
        capsulePanel.backgroundColor = .clear
        capsulePanel.hasShadow = false

        islandHostingView = DraggableIslandHostingView(rootView: DynamicIslandView(vm: islandVM))
        islandHostingView.frame = NSRect(origin: .zero, size: sz)
        islandHostingView.autoresizingMask = [.width, .height]
        islandHostingView.wantsLayer = true
        islandHostingView.layer?.backgroundColor = NSColor.clear.cgColor
        islandHostingView.addSubview(transport.webView)

        capsulePanel.contentView = islandHostingView
        capsulePanel.orderFrontRegardless()

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: capsulePanel,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, !self.isProgrammaticStageResize else { return }
            self.pillCenterX = self.capsulePanel.frame.midX
            self.pillTopY = self.capsulePanel.frame.maxY - self.topStagePad
            UserDefaults.standard.set(self.pillCenterX, forKey: "heydive_pill_center_x")
            UserDefaults.standard.set(self.pillTopY, forKey: "heydive_pill_top_y")
            self.repositionPromptDrawer()
            self.wizardWindow?.repositionIfVisible()
        }
    }

    private func stageFrame(size: NSSize) -> NSRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        var x = round(pillCenterX - size.width * 0.5)
        var maxY = round(pillTopY + topStagePad)
        if let vf = screen?.visibleFrame {
            let maxVisibleW: CGFloat = 304
            let minCenterX = vf.minX + maxVisibleW * 0.5 + 8
            let maxCenterX = vf.maxX - maxVisibleW * 0.5 - 8
            let clampedCenter = max(minCenterX, min(pillCenterX, maxCenterX))
            x = round(clampedCenter - size.width * 0.5)
            maxY = min(maxY, vf.maxY - 2)
        }
        return NSRect(x: x, y: maxY - size.height, width: size.width, height: size.height)
    }

    private func setStageSize(expanded: Bool, active: Bool) {
        let sz = stageSize(expanded: expanded, active: active)
        let rect = stageFrame(size: sz)
        isProgrammaticStageResize = true
        capsulePanel.setFrame(rect, display: true)
        islandHostingView.frame = NSRect(origin: .zero, size: sz)
        isProgrammaticStageResize = false
    }

    private func toggleExpandedPanel() {
        if islandVM.isExpanded {
            collapseExpandedPanel()
        } else {
            expandPanel()
        }
    }

    private func expandPanel() {
        stageCollapseWorkItem?.cancel()
        stageCollapseWorkItem = nil
        hidePromptDrawer()
        islandVM.hasAccessibilityPermission = HeyDivePermissionManager.hasAccessibilityPermission()
        setStageSize(expanded: true, active: islandVM.isActive)
        withAnimation(.spring(response: 0.36, dampingFraction: 0.79)) {
            islandVM.isExpanded = true
        }
        installOutsideClickMonitor()
    }

    private func collapseExpandedPanel() {
        removeOutsideClickMonitor()
        guard islandVM.isExpanded else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            islandVM.isExpanded = false
        }
        let activeSnapshot = islandVM.isActive
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.islandVM.isExpanded else { return }
            self.setStageSize(expanded: false, active: self.islandVM.isActive || activeSnapshot)
        }
        stageCollapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: work)
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.islandVM.isExpanded else { return }
            let pt = NSEvent.mouseLocation
            if !self.currentVisibleIslandFrame().insetBy(dx: -8, dy: -8).contains(pt) {
                DispatchQueue.main.async { self.collapseExpandedPanel() }
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
    }

    private func setupDragAndClickMonitors() {
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] ev in
            guard let self = self, ev.window === self.capsulePanel else { return ev }
            switch ev.type {
            case .leftMouseDown:
                self.dragDownScreenPoint = NSEvent.mouseLocation
                self.dragDownEvent = ev
                self.isDraggingPanel = false
                return ev
            case .leftMouseDragged:
                guard !self.isDraggingPanel,
                      let startPt = self.dragDownScreenPoint,
                      let startEv = self.dragDownEvent else { return ev }
                let cur = NSEvent.mouseLocation
                if hypot(cur.x - startPt.x, cur.y - startPt.y) > 4.5 {
                    self.isDraggingPanel = true
                    self.capsulePanel.performDrag(with: startEv)
                    self.dragDownScreenPoint = nil
                    self.dragDownEvent = nil
                    return nil
                }
                return ev
            case .leftMouseUp:
                let wasDrag = self.isDraggingPanel
                self.isDraggingPanel = false
                self.dragDownScreenPoint = nil
                self.dragDownEvent = nil
                return wasDrag ? nil : ev
            default:
                return ev
            }
        }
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

        let effect = FrostedGlassView(frame: NSRect(x: 0, y: 0, width: w, height: h), cornerRadius: 19)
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
        guard let drawer = promptDrawerPanel else { return }
        let island = currentVisibleIslandFrame()
        drawer.setFrameOrigin(NSPoint(x: round(island.midX - drawer.frame.width * 0.5), y: round(island.minY - drawer.frame.height - 8)))
    }

    private func showTemporaryStatus(_ text: String, duration: TimeInterval = 1.4) {
        toastGeneration &+= 1
        let gen = toastGeneration
        toastClearWorkItem?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
            islandVM.statusToast = text
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.toastGeneration == gen else { return }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                self.islandVM.statusToast = nil
            }
        }
        toastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func startSessionTimer() {
        if sessionStartUptime == nil {
            sessionStartUptime = ProcessInfo.processInfo.systemUptime
        }
        islandVM.elapsedSeconds = 0
        sessionTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, let start = self.sessionStartUptime else { return }
            let elapsed = max(0, Int(ProcessInfo.processInfo.systemUptime - start))
            if self.islandVM.elapsedSeconds != elapsed {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self.islandVM.elapsedSeconds = elapsed
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sessionTimer = timer
    }

    private func stopSessionTimer() {
        sessionTimer?.invalidate()
        sessionTimer = nil
        sessionStartUptime = nil
        islandVM.elapsedSeconds = 0
    }

    // MARK: - Actions & Preferences

    private func onToggleMicMute() {
        isMicMuted.toggle()
        islandVM.isMicMuted = isMicMuted
        transport.setMicMuted(isMicMuted)
        HeyDiveLogger.info("audio.mic_mute_toggled", fields: ["muted": isMicMuted])
        showTemporaryStatus(isMicMuted ? "已静音" : "已开麦", duration: 1.1)
    }

    private func onTogglePromptDrawer() {
        if promptDrawerPanel.isVisible {
            hidePromptDrawer()
        } else {
            collapseExpandedPanel()
            repositionPromptDrawer()
            promptDrawerPanel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            promptDrawerPanel.makeFirstResponder(promptField)
            islandVM.promptDrawerOpen = true
        }
    }

    private func hidePromptDrawer() {
        promptDrawerPanel?.orderOut(nil)
        islandVM.promptDrawerOpen = false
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
            showTemporaryStatus("请先开始")
        }
    }

    private func handlePrimaryIdleAction() {
        if currentMode == .dictate {
            toggleVoiceDictation()
        } else {
            onToggleConnect()
        }
    }

    private func copyLastDictation() {
        let txt = islandVM.lastDictationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !txt.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(txt, forType: .string)
        showTemporaryStatus("已复制", duration: 1.0)
    }

    private func setupGlobalHotkey() {
        globalHotKey.onTrigger = { [weak self] in
            guard let self = self, self.globalHotkeyEnabled else { return }
            if self.currentMode == .dictate && !self.isConnected && !self.isConnecting {
                self.switchSessionMode(.voice)
            }
            self.onToggleConnect()
        }
        globalHotKey.onDictationKeyDown = { [weak self] in
            guard let self = self, self.globalHotkeyEnabled else { return }
            if self.islandVM.isTranscribing { return }
            if self.islandVM.isDictating {
                self.finishAndTranscribeDictation()
                return
            }
            self.dictationKeyDownAt = ProcessInfo.processInfo.systemUptime
            self.startVoiceDictation()
        }
        globalHotKey.onDictationKeyUp = { [weak self] in
            guard let self = self, self.globalHotkeyEnabled, self.islandVM.isDictating else { return }
            let heldSec = ProcessInfo.processInfo.systemUptime - self.dictationKeyDownAt
            // Hold >= 0.38s -> Push-to-Talk auto-submit on release; quick tap -> stay recording until next tap.
            if heldSec >= 0.38 {
                self.finishAndTranscribeDictation()
            }
        }
        if globalHotkeyEnabled {
            globalHotKey.start()
        }
    }

    private func toggleVoiceDictation() {
        if islandVM.isTranscribing { return }
        if islandVM.isDictating {
            finishAndTranscribeDictation()
        } else {
            startVoiceDictation()
        }
    }

    private func startVoiceDictation() {
        guard !isConnected && !isConnecting else {
            showTemporaryStatus("通话中", duration: 1.1)
            return
        }
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        guard !apiKey.isEmpty else {
            wizardWindow.present(connectAfterFinish: false, forceEditCredentials: true)
            return
        }
        collapseExpandedPanel()
        transport.stopVoicePreview()

        let begin: () -> Void = { [weak self] in
            guard let self = self else { return }
            do {
                self.dictationOriginBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                self.dictationSessionGen = self.transcriptCommitter.beginNewSession()
                self.dictationHadProgressiveChunks = false
                try self.dictationRecorder.startRecording()
                VoiceDictationRecorder.warmUpConnection(
                    endpoint: HeyDiveConfigStore.fallbackEndpoints(primary: HeyDiveConfigStore.loadEndpoint()).first
                )
                self.dictationStartUptime = ProcessInfo.processInfo.systemUptime
                self.islandVM.elapsedSeconds = 0
                withAnimation(.spring(response: 0.32, dampingFraction: 0.79)) {
                    self.islandVM.isDictating = true
                    self.islandVM.isTranscribing = false
                }
                self.dictationTimer?.invalidate()
                let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                    guard let self = self, let start = self.dictationStartUptime, self.islandVM.isDictating else { return }
                    let secs = max(0, Int(ProcessInfo.processInfo.systemUptime - start))
                    if self.islandVM.elapsedSeconds != secs {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            self.islandVM.elapsedSeconds = secs
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.dictationTimer = timer
                HeyDiveLogger.info("dictation.started", fields: ["origin_app": self.dictationOriginBundleId ?? ""])
            } catch {
                HeyDiveLogger.error("dictation.start_failed", fields: ["error": error.localizedDescription])
                self.showTemporaryStatus("麦克风失败", duration: 1.8)
            }
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted { begin() } else { self.showTemporaryStatus("无麦权限", duration: 1.8) }
                }
            }
        default:
            showTemporaryStatus("无麦权限", duration: 1.8)
        }
    }

    private func cancelVoiceDictation() {
        dictationTimer?.invalidate()
        dictationTimer = nil
        dictationStartUptime = nil
        dictationOriginBundleId = nil
        dictationSessionGen = transcriptCommitter.beginNewSession()
        dictationHadProgressiveChunks = false
        dictationRecorder.cancelRecording()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
            islandVM.isDictating = false
            islandVM.isTranscribing = false
            islandVM.audioLevel = 0
            islandVM.elapsedSeconds = 0
        }
    }

    private func finishAndTranscribeDictation() {
        dictationTimer?.invalidate()
        dictationTimer = nil
        dictationStartUptime = nil
        let hadProgressive = dictationHadProgressiveChunks
        let gen = dictationSessionGen

        guard let result = dictationRecorder.finishRecordingWAV(hadProgressiveChunks: hadProgressive) else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                islandVM.isDictating = false
                islandVM.isTranscribing = transcriptCommitter.hasInFlightChunks
                islandVM.audioLevel = transcriptCommitter.hasInFlightChunks ? 0.25 : 0
                islandVM.elapsedSeconds = 0
            }
            if !hadProgressive {
                showTemporaryStatus("时间过短", duration: 1.0)
            } else if !transcriptCommitter.hasInFlightChunks {
                showTemporaryStatus("已上屏", duration: 1.0)
            }
            return
        }

        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
            islandVM.isDictating = false
            islandVM.isTranscribing = true
            islandVM.audioLevel = 0.28
        }

        submitDictationChunk(
            generation: gen,
            wavData: result.wavData,
            durationSec: result.durationSec,
            isFinalChunk: true
        )
    }

    private func submitDictationChunk(generation: UInt64, wavData: Data, durationSec: Double, isFinalChunk: Bool) {
        guard let seq = transcriptCommitter.allocateSeq(for: generation) else { return }
        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        let endpoints = HeyDiveConfigStore.fallbackEndpoints(primary: baseUrl)
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        let contextPrompt = transcriptCommitter.recentContextPrompt(maxChars: 80)

        let submittedAt = ProcessInfo.processInfo.systemUptime
        Task {
            let transcribeRes = await VoiceDictationRecorder.transcribe(
                wavData: wavData,
                endpoints: endpoints,
                apiKey: apiKey,
                prompt: contextPrompt
            )
            HeyDiveLogger.info("dictation.latency", fields: [
                "seq": seq,
                "audio_sec": String(format: "%.2f", durationSec),
                "transcribe_ms": Int((ProcessInfo.processInfo.systemUptime - submittedAt) * 1000)
            ])
            await MainActor.run {
                guard generation == self.dictationSessionGen else { return }
                switch transcribeRes {
                case let .success(text):
                    let readyChunks = self.transcriptCommitter.receive(generation: generation, seq: seq, text: text)
                    self.commitReadyDictationChunks(readyChunks, durationSec: durationSec, isFinalChunk: isFinalChunk)
                case let .failure(err):
                    let readyChunks = self.transcriptCommitter.receive(generation: generation, seq: seq, text: nil)
                    if !readyChunks.isEmpty {
                        self.commitReadyDictationChunks(readyChunks, durationSec: durationSec, isFinalChunk: isFinalChunk)
                    }
                    HeyDiveLogger.error("dictation.chunk_failed", fields: [
                        "seq": seq,
                        "error": err.localizedDescription
                    ])
                    if !self.islandVM.isDictating && !self.transcriptCommitter.hasInFlightChunks {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                            self.islandVM.isTranscribing = false
                            self.islandVM.audioLevel = 0
                            self.islandVM.elapsedSeconds = 0
                        }
                        let msg = err.localizedDescription
                        if msg.contains("401") {
                            self.showTemporaryStatus("密钥无效", duration: 1.8)
                            self.wizardWindow.present(forceEditCredentials: true)
                        } else if msg.contains("402") || msg.contains("403") {
                            self.showTemporaryStatus("余额不足", duration: 1.8)
                        } else if msg.contains("404") {
                            self.showTemporaryStatus("语音输入暂不可用", duration: 1.8)
                        } else {
                            self.showTemporaryStatus("识别失败", duration: 1.8)
                        }
                    }
                }
            }
        }
    }

    private func commitReadyDictationChunks(_ chunks: [String], durationSec: Double, isFinalChunk: Bool) {
        let combined = chunks.joined()
        let allDone = !islandVM.isDictating && !transcriptCommitter.hasInFlightChunks
        if allDone {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                islandVM.isTranscribing = false
                islandVM.audioLevel = 0
                islandVM.elapsedSeconds = 0
            }
        }

        guard !combined.isEmpty else {
            if allDone && transcriptCommitter.accumulatedText.isEmpty {
                showTemporaryStatus("未听清", duration: 1.2)
            }
            return
        }

        islandVM.lastDictationText = transcriptCommitter.accumulatedText
        let currentBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let decision = FrontmostAppGuard.evaluate(
            originBundleId: dictationOriginBundleId,
            currentBundleId: currentBundle,
            hasAccessibility: HeyDivePermissionManager.hasAccessibilityPermission()
        )

        switch decision {
        case .pasteDirectly:
            _ = inputEngine.pasteTextAtCursor(combined)
            HeyDiveLogger.info("dictation.committed", fields: [
                "duration_sec": String(format: "%.2f", durationSec),
                "chars": combined.count,
                "mode": "paste_direct",
                "progressive": !isFinalChunk
            ])
            if allDone {
                showTemporaryStatus("已上屏", duration: 1.1)
            }
        case .copyOnlyWindowChanged:
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(transcriptCommitter.accumulatedText, forType: .string)
            HeyDiveLogger.info("dictation.committed", fields: [
                "chars": combined.count,
                "mode": "copy_window_changed",
                "origin": dictationOriginBundleId ?? "",
                "current": currentBundle ?? ""
            ])
            showTemporaryStatus("换窗已复制", duration: 1.5)
        case .copyOnlyNoAccessibility:
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(transcriptCommitter.accumulatedText, forType: .string)
            HeyDiveLogger.info("dictation.committed", fields: [
                "chars": combined.count,
                "mode": "copy_no_ax"
            ])
            if allDone {
                showTemporaryStatus("已复制⌘V", duration: 1.3)
            }
        }
    }

    private func onToggleVisionLens() {
        let nextMode: HeyDiveSessionMode = (currentMode == .voice) ? .screen : .voice
        if !isConnected && !isConnecting {
            switchSessionMode(nextMode)
            showTemporaryStatus(nextMode == .screen ? "看屏已开" : "纯语音", duration: 1.2)
            return
        }
        let hasScreen = HeyDivePermissionManager.hasScreenPermission(verifiedInSession: screenCaptureVerified)
        let missingAX = allowInputControl && !HeyDivePermissionManager.hasAccessibilityPermission()
        if nextMode == .screen && (!hasScreen || missingAX) {
            emergencyStop(reason: "vision_permission_needed")
            currentMode = .screen
            islandVM.mode = .screen
            HeyDiveConfigStore.saveMode(.screen)
            wizardWindow.present(connectAfterFinish: true)
            return
        }
        emergencyStop(reason: "live_vision_toggle")
        currentMode = nextMode
        islandVM.mode = nextMode
        HeyDiveConfigStore.saveMode(nextMode)
        showTemporaryStatus(nextMode == .screen ? "切至看屏" : "切纯语音", duration: 1.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.startLiveSession()
        }
    }

    private func switchSessionMode(_ mode: HeyDiveSessionMode) {
        guard currentMode != mode else { return }
        if isConnected || isConnecting {
            emergencyStop(reason: "mode_switch")
        }
        currentMode = mode
        withAnimation(.spring(response: 0.34, dampingFraction: 0.79)) {
            islandVM.mode = mode
        }
        HeyDiveConfigStore.saveMode(mode)
        HeyDiveLogger.info("session.mode_switched", fields: ["mode": mode.rawValue])
        if mode == .voice {
            scheduleVoicePrewarm(delay: 0.15)
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
        }
    }

    private func selectVoice(_ voiceId: String) {
        let norm = voiceId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return }
        selectedVoice = norm
        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
            islandVM.selectedVoice = norm
        }
        HeyDiveConfigStore.saveVoice(norm)
        HeyDiveLogger.info("voice.selected", fields: ["voice": norm])
    }

    private func previewVoice(_ voiceId: String) {
        let norm = voiceId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return }
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        transport.previewVoice(
            baseUrl: baseUrl,
            fallbackUrls: HeyDiveConfigStore.fallbackEndpoints(primary: baseUrl),
            apiKey: apiKey,
            voice: norm
        )
    }

    private func setCaptionsEnabled(_ enabled: Bool) {
        captionsEnabled = enabled
        islandVM.captionsEnabled = enabled
        HeyDiveConfigStore.saveCaptionsEnabled(enabled)
        if !enabled { captionStripPanel?.hideImmediately() }
    }

    private func setGlobalHotkeyEnabled(_ enabled: Bool) {
        globalHotkeyEnabled = enabled
        islandVM.globalHotkeyEnabled = enabled
        HeyDiveConfigStore.saveGlobalHotkeyEnabled(enabled)
        if enabled { globalHotKey.start() } else { globalHotKey.stop() }
    }

    private func setInputControlEnabled(_ enabled: Bool) {
        if enabled && !HeyDivePermissionManager.hasAccessibilityPermission() {
            allowInputControl = false
            islandVM.allowInputControl = false
            collapseExpandedPanel()
            showTemporaryStatus("需辅助功能", duration: 1.8)
            wizardWindow.present(connectAfterFinish: false, forceEditCredentials: false, manualInspection: true)
            return
        }
        allowInputControl = enabled
        islandVM.allowInputControl = enabled
        if !enabled {
            commandSequencer.cancel { _, type, _ in !MacInputEngine.isCanvasCommandType(type) }
        }
        HeyDiveLogger.info("policy.allow_input_toggled", fields: ["enabled": enabled])
    }

    private func setHighRiskGuardEnabled(_ enabled: Bool) {
        guardHighRiskApps = enabled
        islandVM.guardHighRiskApps = enabled
        inputEngine.courtesyPolicy.guardHighRiskApps = enabled
        HeyDiveLogger.info("policy.high_risk_guard_toggled", fields: ["enabled": enabled])
    }

    private func resetCapsulePosition() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        UserDefaults.standard.removeObject(forKey: "heydive_pill_center_x")
        UserDefaults.standard.removeObject(forKey: "heydive_pill_top_y")
        UserDefaults.standard.removeObject(forKey: "heydive_pill_x")
        UserDefaults.standard.removeObject(forKey: "heydive_pill_y")
        pillCenterX = screen.frame.midX
        pillTopY = screen.visibleFrame.maxY - 10
        setStageSize(expanded: islandVM.isExpanded, active: islandVM.isActive)
        repositionPromptDrawer()
    }

    @objc private func onOpenWizardMenu() {
        wizardWindow.present(connectAfterFinish: false, forceEditCredentials: false, manualInspection: true)
    }

    @objc private func onShowAboutMenu() {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        let alert = NSAlert()
        alert.messageText = "HeyDive \(version)"
        alert.informativeText = "开源跨平台原生实时桌面协作客户端（AGPL-3.0）。\n\nGitHub：https://github.com/heyroute-ai/heydive"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打开 GitHub 仓库")
        alert.addButton(withTitle: "关闭")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "https://github.com/heyroute-ai/heydive") {
            NSWorkspace.shared.open(url)
        }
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
                if self.islandVM.isDictating {
                    DispatchQueue.main.async { self.cancelVoiceDictation() }
                    return
                }
                if self.promptDrawerPanel?.isVisible == true {
                    DispatchQueue.main.async { self.hidePromptDrawer() }
                }
                if self.islandVM.isExpanded {
                    DispatchQueue.main.async { self.collapseExpandedPanel() }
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

    private func scheduleVoicePrewarm(delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.isConnected && !self.isConnecting else { return }
            let apiKey = HeyDiveConfigStore.loadAPIKey()
            guard !apiKey.isEmpty, self.transport.isEngineReady else { return }
            let baseUrl = HeyDiveConfigStore.loadEndpoint()
            self.transport.prewarm(
                baseUrl: baseUrl,
                fallbackUrls: HeyDiveConfigStore.fallbackEndpoints(primary: baseUrl),
                apiKey: apiKey
            )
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

    // MARK: - Session Lifecycle

    private func onToggleConnect() {
        if isConnected || isConnecting {
            emergencyStop(reason: "pill_hangup")
            return
        }
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        let hasScreen = HeyDivePermissionManager.hasScreenPermission(verifiedInSession: screenCaptureVerified)
        let hasAX = HeyDivePermissionManager.hasAccessibilityPermission()
        let missingAX = allowInputControl && !hasAX
        if apiKey.isEmpty || (currentMode == .screen && (!hasScreen || missingAX)) {
            HeyDiveLogger.info("session.connect_gated_by_onboarding", fields: [
                "has_key": !apiKey.isEmpty,
                "has_screen": hasScreen,
                "has_ax": hasAX,
                "allow_input": allowInputControl,
                "mode": currentMode.rawValue
            ])
            wizardWindow.present(connectAfterFinish: true, forceEditCredentials: apiKey.isEmpty)
            return
        }
        startLiveSession()
    }

    private func setupLifecycleObservers() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            if self.isConnected || self.isConnecting || !self.activeSessionId.isEmpty {
                HeyDiveLogger.info("app.system_will_sleep", fields: ["session_id": self.activeSessionId])
                self.emergencyStop(reason: "system_will_sleep")
            }
        }

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                guard let self = self else { exit(0) }
                HeyDiveLogger.info("app.signal_received", fields: ["signal": sig])
                if self.isConnected || self.isConnecting || !self.activeSessionId.isEmpty {
                    NSApp.terminate(nil)
                } else {
                    exit(0)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !isConnected && !isConnecting && activeSessionId.isEmpty {
            return .terminateNow
        }
        if pendingTerminate { return .terminateLater }
        pendingTerminate = true
        terminateReplied = false
        emergencyStop(reason: "app_terminate")

        let timeout = DispatchWorkItem { [weak self] in
            self?.finishTerminationReply(sender)
        }
        terminateTimeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: timeout)
        return .terminateLater
    }

    private func finishTerminationReply(_ sender: NSApplication = NSApp) {
        guard pendingTerminate && !terminateReplied else { return }
        terminateReplied = true
        terminateTimeoutItem?.cancel()
        terminateTimeoutItem = nil
        sender.reply(toApplicationShouldTerminate: true)
    }

    private func cancelHandshakeTimers() {
        readyWatchdogItem?.cancel()
        readyWatchdogItem = nil
        iceDisconnectGraceItem?.cancel()
        iceDisconnectGraceItem = nil
    }

    private func scheduleReadyWatchdog() {
        readyWatchdogItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.readyWatchdogItem = nil
            guard !self.readySeen && self.isConnecting && !self.isConnected else { return }
            HeyDiveLogger.warn("session.ready_timeout", fields: ["session_id": self.activeSessionId])
            self.emergencyStop(reason: "ready_timeout")
            self.showTemporaryStatus("握手超时", duration: 2.4)
        }
        readyWatchdogItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: item)
    }

    private func scheduleIceDisconnectGrace() {
        guard iceDisconnectGraceItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.iceDisconnectGraceItem = nil
            guard self.isConnected || self.isConnecting else { return }
            HeyDiveLogger.warn("session.ice_disconnect_timeout", fields: ["session_id": self.activeSessionId])
            self.emergencyStop(reason: "ice_disconnected")
            self.showTemporaryStatus("连接断开", duration: 2.2)
        }
        iceDisconnectGraceItem = item
        showTemporaryStatus("网络波动", duration: 5.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: item)
    }

    private func cancelIceDisconnectGrace() {
        iceDisconnectGraceItem?.cancel()
        iceDisconnectGraceItem = nil
    }

    private func resetSessionUIState() {
        cancelHandshakeTimers()
        stopSessionTimer()
        captionStripPanel?.hideImmediately()
        hidePromptDrawer()
        activeSessionId = ""
        lastTotalBilledSec = 0
        readySeen = false
        isConnecting = false
        isConnected = false
        islandVM.audioLevel = 0
        let engine = inputEngine
        commandSequencer.cancelAll { engine.releaseAll() }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
            islandVM.isConnecting = false
            islandVM.isConnected = false
        }
        if !islandVM.isExpanded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self, !self.islandVM.isExpanded && !self.islandVM.isActive else { return }
                self.setStageSize(expanded: false, active: false)
            }
        }
    }

    private func startLiveSession() {
        guard !isConnected && !isConnecting else { return }
        guard transport.isEngineReady else {
            showTemporaryStatus("稍候重试")
            return
        }

        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        guard !apiKey.isEmpty else {
            wizardWindow.present(connectAfterFinish: true, forceEditCredentials: true)
            return
        }
        collapseExpandedPanel()
        transport.stopVoicePreview()

        connectAttemptSeq &+= 1
        let attemptSeq = connectAttemptSeq
        readySeen = false
        isConnecting = true
        setStageSize(expanded: false, active: true)
        withAnimation(.spring(response: 0.36, dampingFraction: 0.79)) {
            islandVM.isConnecting = true
        }

        HeyDiveLogger.info("session.connecting", fields: [
            "endpoint": baseUrl,
            "mic_muted": isMicMuted
        ])

        Task {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            let stillActiveAfterMic = await MainActor.run {
                self.connectAttemptSeq == attemptSeq && self.isConnecting
            }
            guard stillActiveAfterMic else { return }

            let canUseMic = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
            if self.currentMode == .voice {
                await MainActor.run {
                    guard self.connectAttemptSeq == attemptSeq && self.isConnecting else { return }
                    self.transport.connect(
                        baseUrl: baseUrl,
                        fallbackUrls: HeyDiveConfigStore.fallbackEndpoints(primary: baseUrl),
                        apiKey: apiKey,
                        enableMic: canUseMic,
                        muted: self.isMicMuted,
                        effort: "low",
                        width: 0,
                        height: 0,
                        mode: "voice",
                        voice: self.selectedVoice
                    )
                }
                return
            }
            do {
                try await capturer.startCapture()
                let shouldConnect = await MainActor.run { () -> Bool in
                    guard self.connectAttemptSeq == attemptSeq && self.isConnecting else { return false }
                    self.screenCaptureVerified = true
                    self.transport.connect(
                        baseUrl: baseUrl,
                        fallbackUrls: HeyDiveConfigStore.fallbackEndpoints(primary: baseUrl),
                        apiKey: apiKey,
                        enableMic: canUseMic,
                        muted: self.isMicMuted,
                        effort: "low",
                        width: self.capturer.captureWidth,
                        height: self.capturer.captureHeight,
                        mode: "screen",
                        voice: self.selectedVoice
                    )
                    return true
                }
                if !shouldConnect {
                    await capturer.stopCapture()
                }
            } catch {
                HeyDiveLogger.error("session.capture_failed", fields: ["error": error.localizedDescription])
                await MainActor.run {
                    guard self.connectAttemptSeq == attemptSeq && self.isConnecting else { return }
                    self.resetSessionUIState()
                    self.wizardWindow.present(connectAfterFinish: true)
                }
            }
        }
    }

    public func emergencyStop(reason: String = "manual") {
        connectAttemptSeq &+= 1
        let elapsed = sessionStartUptime.map { max(0, Int(ProcessInfo.processInfo.systemUptime - $0)) } ?? 0
        HeyDiveLogger.info("session.stopping", fields: [
            "reason": reason,
            "session_id": activeSessionId,
            "elapsed_sec": elapsed,
            "last_total_billed_sec": lastTotalBilledSec
        ])
        overlayPanel.canvas.clearImmediately()
        Task { await capturer.stopCapture() }

        let baseUrl = HeyDiveConfigStore.loadEndpoint()
        let apiKey = HeyDiveConfigStore.loadAPIKey()
        transport.disconnect(baseUrl: baseUrl, apiKey: apiKey)

        resetSessionUIState()
    }

    private func handleTransportEvent(_ event: RealtimeTransportEvent) {
        switch event {
        case let .status(text):
            if isConnecting && !isConnected {
                islandVM.statusToast = String(text.prefix(4))
            }
        case let .iceStateChanged(state):
            HeyDiveLogger.info("session.ice_state", fields: ["session_id": activeSessionId, "state": state])
            if state == "connected" || state == "completed" {
                cancelIceDisconnectGrace()
                if isConnecting && !isConnected {
                    islandVM.statusToast = "握手中"
                } else if isConnected {
                    islandVM.statusToast = nil
                }
            } else if state == "disconnected" {
                if isConnected || isConnecting {
                    scheduleIceDisconnectGrace()
                }
            } else if state == "failed" || state == "closed" {
                if isConnected || isConnecting {
                    emergencyStop(reason: state == "failed" ? "ice_failed" : "ice_closed")
                    showTemporaryStatus("连接断开", duration: 2.2)
                }
            }
        case let .transportRetry(attempt, reason):
            HeyDiveLogger.warn("session.transport_retry", fields: ["session_id": activeSessionId, "attempt": attempt, "reason": reason])
            readyWatchdogItem?.cancel()
            readyWatchdogItem = nil
            if isConnecting && !isConnected {
                islandVM.statusToast = "换线重连"
            }
        case let .sessionResuming(attempt, reason):
            HeyDiveLogger.warn("session.resuming", fields: ["session_id": activeSessionId, "attempt": attempt, "reason": reason])
            cancelHandshakeTimers()
            // Nobody can see or stop what is still queued, so none of it may run after the gap.
            let engine = inputEngine
            commandSequencer.cancelAll { engine.releaseAll() }
            overlayPanel.canvas.clearImmediately()
            showTemporaryStatus("正在恢复", duration: 40)
        case let .pathChanged(id, reason, rttMs):
            HeyDiveLogger.info("session.path", fields: [
                "session_id": activeSessionId, "path": id, "reason": reason, "rtt_ms": Int(rttMs)
            ])
        case .dataChannelOpen:
            HeyDiveLogger.info("session.dc_open", fields: ["session_id": activeSessionId])
            if isConnecting && !isConnected {
                islandVM.statusToast = "就绪中"
            }
        case let .micStatus(available, reason):
            if !available {
                HeyDiveLogger.warn("audio.mic_unavailable", fields: ["session_id": activeSessionId, "reason": reason])
                if isConnected || isConnecting {
                    showTemporaryStatus("无麦仅听", duration: 2.4)
                }
            }
        case let .notice(msg):
            HeyDiveLogger.warn("session.notice", fields: ["session_id": activeSessionId, "message": msg])
            if !msg.isEmpty { showTemporaryStatus(String(msg.prefix(6)), duration: 2.0) }
        case let .dcSendError(op, msg):
            HeyDiveLogger.warn("datachannel.send_failed", fields: ["session_id": activeSessionId, "op": op, "error": msg])
        case let .sessionCreated(sessionId, heartbeatSec, initialBilledSec):
            activeSessionId = sessionId
            lastTotalBilledSec = initialBilledSec
            HeyDiveLogger.info("session.created", fields: [
                "session_id": sessionId,
                "heartbeat_sec": heartbeatSec,
                "initial_billed_sec": initialBilledSec
            ])
            if isConnecting && !isConnected && !readySeen {
                scheduleReadyWatchdog()
            }
        case let .heartbeat(sessionId, deltaSec, totalBilledSec, statusCode):
            lastTotalBilledSec = totalBilledSec
            HeyDiveLogger.info("session.heartbeat", fields: [
                "session_id": sessionId,
                "delta_sec": deltaSec,
                "total_billed_sec": totalBilledSec,
                "http_status": statusCode
            ])
        case .ready:
            readySeen = true
            cancelHandshakeTimers()
            HeyDiveLogger.info("session.ready", fields: ["session_id": activeSessionId])
            if !isConnected {
                isConnecting = false
                isConnected = true
                islandVM.isConnecting = false
                islandVM.isConnected = true
                islandVM.statusToast = nil
                startSessionTimer()
                if currentMode == .voice {
                    showTemporaryStatus("请说话", duration: 1.2)
                }
            } else {
                showTemporaryStatus("已恢复", duration: 1.6)
            }
        case let .audioLevel(level):
            if isConnected || isConnecting {
                islandVM.audioLevel = Double(level)
            }
        case let .transcript(role, text, _):
            if captionsEnabled && (isConnected || isConnecting) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                captionStripPanel?.updateCaption(role: role, text: text, anchorFrame: currentVisibleIslandFrame())
            }
        case .transcriptCleared:
            captionStripPanel?.hideImmediately()
        case .bargeIn:
            // The user talked over the reply: annotations that were still waiting belong to speech
            // nobody will hear. Mouse and keyboard steps go on; the provider cancels those itself.
            commandSequencer.cancel { _, type, started in
                !started && MacInputEngine.isCanvasCommandType(type) && !MacInputEngine.isCanvasClearType(type)
            }
        case let .metrics(values):
            HeyDiveLogger.info("session.latency", fields: values.reduce(into: ["session_id": activeSessionId]) { fields, item in
                fields[item.key] = String(format: "%.1f", item.value)
            })
        case let .voicePreviewState(voice, playing):
            previewingVoice = playing ? voice : nil
            islandVM.previewingVoice = previewingVoice
        case let .disconnected(sessionId, totalBilledSec):
            if !sessionId.isEmpty {
                HeyDiveLogger.info("session.hangup_settled", fields: ["session_id": sessionId, "total_billed_sec": totalBilledSec])
            }
            Task { await capturer.stopCapture() }
            resetSessionUIState()
            if pendingTerminate {
                finishTerminationReply()
            } else {
                scheduleVoicePrewarm(delay: 0.5)
            }
        case let .error(msg):
            HeyDiveLogger.error("session.error", fields: ["session_id": activeSessionId, "message": msg])
            let short: String
            if msg.contains("401") {
                short = "密钥无效"
            } else if msg.contains("402") || msg.contains("insufficient_user_quota") || msg.contains("余额") {
                short = "余额不足"
            } else if msg.contains("403") {
                short = "无权访问"
            } else if msg.contains("404") {
                short = "会话已断"
            } else if msg.contains("分组") {
                short = "分组不支持"
            } else if msg.contains("连接断开") {
                short = "连接断开"
            } else if msg.contains("超时") {
                short = "握手超时"
            } else if msg.contains("心跳") {
                short = "心跳中断"
            } else {
                short = "连接异常"
            }
            overlayPanel.canvas.clearImmediately()
            Task { await capturer.stopCapture() }
            resetSessionUIState()
            showTemporaryStatus(short, duration: 2.6)
            // With the brackets: a request id in another error may contain the same digits.
            if msg.contains("(401)") {
                // The key was deleted on the site, or never worked.
                wizardWindow.present(connectAfterFinish: true, forceEditCredentials: true)
            }
        case let .commands(updates, cancelledIds, vw, vh, baseUs):
            if !cancelledIds.isEmpty {
                let ids = Set(cancelledIds)
                commandSequencer.cancel { id, _, _ in ids.contains(id) }
            }
            runCommands(updates, vw: vw, vh: vh, baseUs: baseUs)
        }
    }

    private func runCommands(_ updates: [[String: Any]], vw: CGFloat, vh: CGFloat, baseUs: Int64) {
        var batch: [CommandSequencer.Command] = []
        var endsSession = false
        for update in updates {
            guard let id = update["command_id"] as? String,
                  let payload = update["command"] as? [String: Any] else { continue }
            let type = (payload["type"] as? String) ?? ""
            batch.append(.init(id: id, type: type, payload: payload))
            if type == "computer.stop" {
                // "Stop" must not wait behind whatever is still queued or sleeping.
                commandSequencer.cancel { _, _, _ in true }
            }
            if type == "computer.stop" || type == "computer.hangup" {
                endsSession = true
                break
            }
        }
        guard !batch.isEmpty else { return }

        let arrivedAt = ProcessInfo.processInfo.systemUptime
        let canvas = overlayPanel.canvas
        let engine = inputEngine
        let allowInput = allowInputControl
        let sessionId = activeSessionId
        commandSequencer.submit(batch) { command in
            if command.type == "computer.hangup" || command.type == "computer.stop" { return true }
            if MacInputEngine.isCanvasCommandType(command.type) {
                return DispatchQueue.main.sync {
                    !command.token.isCancelled
                        && engine.executeCanvasCommand(cmd: command.payload, vw: vw, vh: vh, overlay: canvas)
                }
            }
            return engine.executeInputCommand(
                cmd: command.payload, vw: vw, vh: vh, overlay: canvas, allowInput: allowInput, token: command.token
            )
        } completion: { [weak self] results in
            HeyDiveLogger.info("session.commands", fields: [
                "session_id": sessionId,
                "count": results.count,
                "ok": results.filter { $0.outcome == .succeeded }.count,
                "cancelled": results.filter { $0.outcome == .cancelled }.count,
                "types": results.map(\.type).joined(separator: ","),
                "queued_ms": Int(results.first?.queuedMs ?? 0),
                "done_ms": Int((ProcessInfo.processInfo.systemUptime - arrivedAt) * 1000)
            ])
            let acks = results.map { result -> [String: Any] in
                var item: [String: Any] = [
                    "command_id": result.id,
                    "status": result.outcome == .succeeded ? "succeeded" : "failed",
                    "timestamp": baseUs
                ]
                if result.outcome != .succeeded {
                    item["code"] = result.outcome == .cancelled ? "cancelled" : "execution_failed"
                }
                return item
            }
            let held = engine.activeModifiersList
            DispatchQueue.main.async {
                guard let self = self, self.activeSessionId == sessionId else { return }
                self.transport.acknowledgeCommands(results: acks, heldModifiers: held)
                if endsSession { self.emergencyStop(reason: "remote_hangup") }
            }
        }
    }
}
