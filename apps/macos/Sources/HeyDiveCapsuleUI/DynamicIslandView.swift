import AppKit
import HeyDiveCore
import SwiftUI

public final class HeyDiveIslandViewModel: ObservableObject {
    @Published public var mode: HeyDiveSessionMode = .voice
    @Published public var selectedVoice: String = "marin"
    @Published public var previewingVoice: String? = nil
    @Published public var captionsEnabled: Bool = false
    @Published public var globalHotkeyEnabled: Bool = true
    @Published public var allowInputControl: Bool = true
    @Published public var guardHighRiskApps: Bool = true

    @Published public var isExpanded: Bool = false
    @Published public var isConnecting: Bool = false
    @Published public var isConnected: Bool = false
    @Published public var isDictating: Bool = false
    @Published public var isTranscribing: Bool = false
    @Published public var isMicMuted: Bool = false
    @Published public var elapsedSeconds: Int = 0
    @Published public var audioLevel: Double = 0.0
    @Published public var statusToast: String? = nil
    @Published public var lastDictationText: String = ""
    @Published public var hasAccessibilityPermission: Bool = true
    @Published public var promptDrawerOpen: Bool = false
    /// Replaces the footer's plain "更新" while there is something to say about an update.
    @Published public var updateLabel: String? = nil

    public var onToggleExpand: (() -> Void)?
    public var onSelectMode: ((HeyDiveSessionMode) -> Void)?
    public var onPrimaryAction: (() -> Void)?
    public var onToggleVisionLens: (() -> Void)?
    public var onToggleDictation: (() -> Void)?
    public var onCancelDictation: (() -> Void)?
    public var onCopyLastDictation: (() -> Void)?
    public var onRequestAccessibility: (() -> Void)?
    public var onToggleConnect: (() -> Void)?
    public var onToggleMicMute: (() -> Void)?
    public var onTogglePromptDrawer: (() -> Void)?
    public var onSelectVoice: ((String) -> Void)?
    public var onPreviewVoice: ((String) -> Void)?
    public var onToggleCaptions: ((Bool) -> Void)?
    public var onToggleHotkey: ((Bool) -> Void)?
    public var onToggleInputControl: ((Bool) -> Void)?
    public var onToggleHighRiskGuard: ((Bool) -> Void)?
    public var onWizard: (() -> Void)?
    public var onResetPosition: (() -> Void)?
    public var onOpenLogs: (() -> Void)?
    public var onUpdate: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init() {}

    public var isActive: Bool { isConnected || isConnecting }
    public var isDictationBusy: Bool { isDictating || isTranscribing }

    public var voiceOption: HeyDiveVoiceOption {
        HeyDiveConfigStore.curatedVoices.first(where: { $0.id == selectedVoice.lowercased() })
            ?? HeyDiveConfigStore.curatedVoices[0]
    }

    public var modeDisplayName: String {
        switch mode {
        case .dictate: return "语音输入"
        case .voice: return "语音对话"
        case .screen: return "看屏协作"
        }
    }

    public var orbVoiceStyle: String {
        if isDictationBusy || mode == .dictate {
            return "shimmer"
        }
        return selectedVoice
    }

    public var accentColor: Color {
        if isDictationBusy || mode == .dictate {
            return Color(red: 0.72, green: 0.56, blue: 0.99)
        }
        if mode == .screen {
            return Color(red: 0.22, green: 0.78, blue: 0.99)
        }
        return VoicePalette.forVoice(selectedVoice).primary
    }

    public var formattedTime: String {
        String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    public var headerDisplayText: String {
        if let toast = statusToast, !toast.isEmpty {
            return toast
        }
        if isTranscribing {
            return "识别中"
        }
        if isDictating {
            return formattedTime
        }
        if isConnecting {
            return "连接中"
        }
        if isConnected {
            return formattedTime
        }
        return modeDisplayName
    }
}

private struct SpringPillButtonStyle: ButtonStyle {
    var hoverScale: CGFloat = 1.04
    var pressScale: CGFloat = 0.92
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressScale : (isHovered ? hoverScale : 1.0))
            .animation(.spring(response: 0.22, dampingFraction: 0.70), value: configuration.isPressed)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

private struct VisualEffectBackdrop: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .vibrantDark)
        v.wantsLayer = true
        v.layer?.cornerRadius = cornerRadius
        v.layer?.cornerCurve = .continuous
        v.layer?.masksToBounds = true
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.layer?.cornerRadius = cornerRadius
    }
}

public struct DynamicIslandView: View {
    @ObservedObject public var vm: HeyDiveIslandViewModel
    @Namespace private var islandNS

    private let springMorph = Animation.spring(response: 0.35, dampingFraction: 0.79)
    private let dictateAccent = Color(red: 0.72, green: 0.56, blue: 0.99)
    private let voiceAccent = Color(red: 0.20, green: 0.83, blue: 0.60)
    private let screenAccent = Color(red: 0.22, green: 0.78, blue: 0.99)

    public init(vm: HeyDiveIslandViewModel) {
        self.vm = vm
    }

    private var islandWidth: CGFloat {
        if vm.isExpanded { return 312 }
        if vm.isDictationBusy { return 216 }
        if vm.isActive { return 268 }
        if vm.statusToast != nil { return 194 }
        return 178
    }

    private var islandRadius: CGFloat {
        vm.isExpanded ? 24 : 20
    }

    public var body: some View {
        VStack(alignment: .center, spacing: 0) {
            VStack(spacing: 0) {
                if vm.isExpanded {
                    expandedPanelContent
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.95, anchor: .top))
                        ))
                } else {
                    collapsedPillContent
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(width: islandWidth)
            .background(islandBackground)
            .clipShape(RoundedRectangle(cornerRadius: islandRadius, style: .continuous))
            .overlay(islandSpecularBorder)
            .shadow(color: Color.black.opacity(vm.isExpanded ? 0.50 : 0.40), radius: vm.isExpanded ? 20 : 12, x: 0, y: vm.isExpanded ? 10 : 5)
            .animation(springMorph, value: vm.isExpanded)
            .animation(springMorph, value: vm.isActive)
            .animation(springMorph, value: vm.isDictationBusy)
            .animation(springMorph, value: vm.mode)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: vm.statusToast)
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var islandBackground: some View {
        ZStack {
            VisualEffectBackdrop(cornerRadius: islandRadius)
            RoundedRectangle(cornerRadius: islandRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.84),
                            Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.90)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            RadialGradient(
                colors: [vm.accentColor.opacity(vm.isExpanded ? 0.12 : 0.10), Color.clear],
                center: .topLeading,
                startRadius: 2,
                endRadius: vm.isExpanded ? 190 : 96
            )
            .animation(.easeInOut(duration: 0.40), value: vm.selectedVoice)
            .animation(.easeInOut(duration: 0.35), value: vm.mode)
        }
    }

    private var islandSpecularBorder: some View {
        RoundedRectangle(cornerRadius: islandRadius, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.24),
                        Color.white.opacity(0.08),
                        Color.white.opacity(0.05)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
    }

    // MARK: - Collapsed Capsule (One Accent Only — 178x40 Idle / 216x40 Dictation / 268x40 Call)

    private var collapsedPillContent: some View {
        HStack(spacing: 6) {
            // Left: Living Fluid Orb + clear mode label / timer + chevron
            Button {
                if !vm.isDictationBusy {
                    vm.onToggleExpand?()
                }
            } label: {
                HStack(spacing: 6) {
                    FluidVoiceOrbView(
                        voiceId: vm.orbVoiceStyle,
                        isScreenMode: !vm.isDictationBusy && vm.mode == .screen,
                        audioLevel: vm.audioLevel,
                        isActive: vm.isActive || vm.isDictationBusy,
                        isPreviewing: vm.previewingVoice != nil || vm.isTranscribing,
                        size: (vm.isActive || vm.isDictationBusy) ? 22 : 20
                    )

                    Text(vm.headerDisplayText)
                        .font(.system(size: 12, weight: .semibold, design: (vm.isConnected || vm.isDictating) ? .monospaced : .default))
                        .foregroundStyle(Color.white.opacity(0.94))
                        .lineLimit(1)
                        .contentTransition((vm.isConnected || vm.isDictating) ? .numericText() : .interpolate)
                        .id((vm.isConnected || vm.isDictating) ? "timer" : vm.headerDisplayText)
                        .transition(.asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)
                        ))
                        .animation(.spring(response: 0.28, dampingFraction: 0.80), value: vm.headerDisplayText)

                    if !vm.isActive && !vm.isDictationBusy && vm.statusToast == nil {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.48))
                            .rotationEffect(.degrees(vm.isExpanded ? 180 : 0))
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(SpringPillButtonStyle(hoverScale: 1.02, pressScale: 0.96))
            .help("轻点切换模式与音色，拖拽可移动位置")

            Spacer(minLength: 0)

            if vm.isDictationBusy {
                // Active Dictation state
                circleActionButton(
                    symbol: "xmark",
                    tint: Color.white.opacity(0.80),
                    bg: Color.white.opacity(0.10),
                    border: .clear,
                    tooltip: "取消语音输入 (Esc)"
                ) {
                    vm.onCancelDictation?()
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))

                Button {
                    vm.onToggleDictation?()
                } label: {
                    Image(systemName: vm.isTranscribing ? "ellipsis" : "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 26)
                        .background(
                            LinearGradient(
                                colors: [dictateAccent.opacity(0.98), dictateAccent.opacity(0.74)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6))
                        .shadow(color: dictateAccent.opacity(0.42), radius: 6, y: 2)
                }
                .buttonStyle(SpringPillButtonStyle(hoverScale: 1.05, pressScale: 0.91))
                .disabled(vm.isTranscribing)
                .help("结束录音并上屏 (⌥D)")
            } else if vm.isActive {
                // Active Call / Screen state
                circleActionButton(
                    symbol: vm.isMicMuted ? "mic.slash.fill" : "mic.fill",
                    tint: vm.isMicMuted ? Color(red: 1.0, green: 0.44, blue: 0.42) : .white,
                    bg: vm.isMicMuted ? Color(red: 0.96, green: 0.26, blue: 0.24).opacity(0.28) : Color.white.opacity(0.10),
                    border: vm.isMicMuted ? Color(red: 0.96, green: 0.26, blue: 0.24).opacity(0.50) : .clear,
                    tooltip: vm.isMicMuted ? "取消静音" : "静音麦克风"
                ) {
                    vm.onToggleMicMute?()
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))

                circleActionButton(
                    symbol: vm.mode == .screen ? "sparkles.tv" : "display",
                    tint: vm.mode == .screen ? screenAccent : Color.white.opacity(0.72),
                    bg: vm.mode == .screen ? screenAccent.opacity(0.22) : Color.white.opacity(0.08),
                    border: vm.mode == .screen ? screenAccent.opacity(0.58) : .clear,
                    tooltip: vm.mode == .screen ? "切回纯语音（免录屏）" : "热切开启看屏协作"
                ) {
                    vm.onToggleVisionLens?()
                }
                .symbolEffect(.bounce, value: vm.mode)
                .transition(.scale(scale: 0.6).combined(with: .opacity))

                circleActionButton(
                    symbol: "character.bubble",
                    tint: vm.promptDrawerOpen ? vm.accentColor : .white,
                    bg: vm.promptDrawerOpen ? vm.accentColor.opacity(0.20) : Color.white.opacity(0.10),
                    border: vm.promptDrawerOpen ? vm.accentColor.opacity(0.45) : .clear,
                    tooltip: "文字输入指令"
                ) {
                    vm.onTogglePromptDrawer?()
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))

                Button {
                    vm.onToggleConnect?()
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 26)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.98, green: 0.34, blue: 0.30), Color(red: 0.86, green: 0.19, blue: 0.22)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6))
                        .shadow(color: Color.red.opacity(0.42), radius: 6, y: 2)
                }
                .buttonStyle(SpringPillButtonStyle(hoverScale: 1.05, pressScale: 0.91))
                .help("结束会话 (⌥Space)")
            } else {
                // Idle State: Single focused primary action pill — zero visual clutter
                Button {
                    vm.onPrimaryAction?()
                } label: {
                    Image(systemName: primaryIdleSymbol)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 46, height: 26)
                        .background(
                            LinearGradient(
                                colors: [vm.accentColor.opacity(0.98), vm.accentColor.opacity(0.75)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6))
                        .shadow(color: vm.accentColor.opacity(0.40), radius: 6, y: 2)
                }
                .buttonStyle(SpringPillButtonStyle(hoverScale: 1.05, pressScale: 0.91))
                .help(primaryIdleTooltip)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(height: 40)
    }

    private var primaryIdleSymbol: String {
        switch vm.mode {
        case .dictate: return "mic.fill"
        case .voice: return "waveform"
        case .screen: return "sparkles.tv"
        }
    }

    private var primaryIdleTooltip: String {
        switch vm.mode {
        case .dictate: return "开始语音输入上屏 (⌥D)"
        case .voice: return "开始实时语音对话 (⌥Space)"
        case .screen: return "开始看屏桌面协作 (⌥Space)"
        }
    }

    private func circleActionButton(
        symbol: String,
        tint: Color,
        bg: Color,
        border: Color,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(Circle().fill(bg))
                .overlay(Circle().strokeBorder(border, lineWidth: 0.75))
        }
        .buttonStyle(SpringPillButtonStyle(hoverScale: 1.08, pressScale: 0.88))
        .help(tooltip)
    }

    // MARK: - Expanded Unified Dynamic Island Panel (3-Way Liquid Mode Switch + Dynamic Subtraction)

    private var expandedPanelContent: some View {
        VStack(spacing: 10) {
            // Top bar: 3-way liquid sliding mode switch + collapse button
            HStack(spacing: 6) {
                threeWayModeToggle

                Button {
                    vm.onToggleExpand?()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(SpringPillButtonStyle(hoverScale: 1.10, pressScale: 0.88))
                .help("收起")
            }
            .padding(.top, 1)

            // Dynamic content by mode (shows ONLY what belongs to the active mode)
            if vm.mode == .dictate {
                dictateExpandedContent
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)),
                        removal: .opacity
                    ))
            } else {
                voiceAndScreenExpandedContent
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)),
                        removal: .opacity
                    ))
            }

            // Hairline divider + airy footer actions
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.6)
                .padding(.top, 1)

            HStack(spacing: 4) {
                footerAction("配置") { vm.onWizard?() }
                footerAction("归位") { vm.onResetPosition?() }
                footerAction("日志") { vm.onOpenLogs?() }
                footerAction(vm.updateLabel ?? "更新", isHighlighted: vm.updateLabel != nil) { vm.onUpdate?() }
                footerAction("退出", isDestructive: true) { vm.onQuit?() }
            }
            .padding(.bottom, 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private var threeWayModeToggle: some View {
        HStack(spacing: 0) {
            modeSegment(target: .dictate, icon: "mic.fill", label: "语音输入", accent: dictateAccent)
            modeSegment(target: .voice, icon: "waveform", label: "语音对话", accent: voiceAccent)
            modeSegment(target: .screen, icon: "display", label: "看屏协作", accent: screenAccent)
        }
        .padding(2.5)
        .background(Capsule().fill(Color.white.opacity(0.065)))
    }

    private func modeSegment(target: HeyDiveSessionMode, icon: String, label: String, accent: Color) -> some View {
        let selected = vm.mode == target
        return Button {
            withAnimation(springMorph) {
                vm.onSelectMode?(target)
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .bold))
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? .white : Color.white.opacity(0.55))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background {
                if selected {
                    Capsule()
                        .fill(accent.opacity(0.30))
                        .overlay(Capsule().strokeBorder(accent.opacity(0.62), lineWidth: 0.65))
                        .shadow(color: accent.opacity(0.32), radius: 5, y: 1)
                        .matchedGeometryEffect(id: "modeThumb", in: islandNS)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var dictateExpandedContent: some View {
        VStack(spacing: 8) {
            // Guide card
            HStack(spacing: 10) {
                FluidVoiceOrbView(
                    voiceId: "shimmer",
                    isScreenMode: false,
                    audioLevel: vm.audioLevel,
                    isActive: vm.isDictationBusy,
                    isPreviewing: vm.isTranscribing,
                    size: 28
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("按住 ⌥D 说话，松手秒上屏")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("也支持短按开始 / 再按结束，任意输入框可用")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.54))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.045))
            )

            // Last dictation transcript preview + 1-click re-copy
            if !vm.lastDictationText.isEmpty {
                HStack(spacing: 8) {
                    Text(vm.lastDictationText)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.80))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        vm.onCopyLastDictation?()
                    } label: {
                        Text("复制")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(dictateAccent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(dictateAccent.opacity(0.16)))
                    }
                    .buttonStyle(SpringPillButtonStyle(hoverScale: 1.05, pressScale: 0.92))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(0.035))
                )
            }

            // Accessibility prompt banner if AX is not granted yet (prevents silent copy-only confusion)
            if !vm.hasAccessibilityPermission {
                Button {
                    vm.onRequestAccessibility?()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(dictateAccent)
                        Text("开启辅助功能即可自动上屏（当前仅复制）")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(dictateAccent)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(dictateAccent.opacity(0.16))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(dictateAccent.opacity(0.45), lineWidth: 0.7)
                    )
                }
                .buttonStyle(SpringPillButtonStyle(hoverScale: 1.01, pressScale: 0.97))
            }

            // Dictate preferences
            HStack(spacing: 6) {
                preferenceChip(
                    symbol: "keyboard",
                    title: "全局快捷键",
                    isOn: vm.globalHotkeyEnabled
                ) {
                    vm.onToggleHotkey?(!vm.globalHotkeyEnabled)
                }
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(dictateAccent.opacity(0.85))
                    Text("中英自动识别")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.74))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 31)
                .background(Capsule().fill(Color.white.opacity(0.04)))
            }
        }
    }

    private var voiceAndScreenExpandedContent: some View {
        VStack(spacing: 9) {
            // Current voice identity strip
            HStack(spacing: 8) {
                FluidVoiceOrbView(
                    voiceId: vm.selectedVoice,
                    isScreenMode: vm.mode == .screen,
                    audioLevel: vm.audioLevel,
                    isActive: vm.isActive,
                    isPreviewing: vm.previewingVoice != nil,
                    size: 28
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(vm.voiceOption.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(shortDesc(vm.voiceOption.desc))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(vm.accentColor.opacity(0.90))
                }
                Spacer(minLength: 0)
                Text("⌥Space 开麦 · ⌥D 输入")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
            }
            .padding(.horizontal, 4)

            voiceMatrix

            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    preferenceChip(
                        symbol: "captions.bubble.fill",
                        title: "实时字幕",
                        isOn: vm.captionsEnabled
                    ) {
                        vm.onToggleCaptions?(!vm.captionsEnabled)
                    }
                    preferenceChip(
                        symbol: "keyboard",
                        title: "全局快捷键",
                        isOn: vm.globalHotkeyEnabled
                    ) {
                        vm.onToggleHotkey?(!vm.globalHotkeyEnabled)
                    }
                }

                if vm.mode == .screen {
                    HStack(spacing: 6) {
                        preferenceChip(
                            symbol: "cursorarrow.click.2",
                            title: "键鼠协同",
                            isOn: vm.allowInputControl
                        ) {
                            vm.onToggleInputControl?(!vm.allowInputControl)
                        }
                        preferenceChip(
                            symbol: "checkmark.shield.fill",
                            title: "安全护栏",
                            isOn: vm.guardHighRiskApps
                        ) {
                            vm.onToggleHighRiskGuard?(!vm.guardHighRiskApps)
                        }
                    }
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)),
                        removal: .opacity.combined(with: .scale(scale: 0.94, anchor: .top))
                    ))
                }
            }
        }
    }

    private var voiceMatrix: some View {
        let cols = [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)]
        return LazyVGrid(columns: cols, spacing: 4) {
            ForEach(HeyDiveConfigStore.curatedVoices, id: \.id) { opt in
                let isSelected = vm.selectedVoice.lowercased() == opt.id
                let isPlaying = vm.previewingVoice == opt.id
                let pal = VoicePalette.forVoice(opt.id)

                HStack(spacing: 4) {
                    Button {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                            vm.onSelectVoice?(opt.id)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(opt.name)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : Color.white.opacity(0.84))
                            Text(shortDesc(opt.desc))
                                .font(.system(size: 9.5, weight: .regular))
                                .foregroundStyle(isSelected ? pal.primary.opacity(0.95) : Color.white.opacity(0.42))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        vm.onPreviewVoice?(opt.id)
                    } label: {
                        Group {
                            if isPlaying {
                                MiniEqualizerView(color: pal.primary)
                            } else {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(isSelected ? pal.primary : Color.white.opacity(0.62))
                            }
                        }
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(isPlaying ? pal.primary.opacity(0.22) : Color.white.opacity(0.07)))
                    }
                    .buttonStyle(SpringPillButtonStyle(hoverScale: 1.12, pressScale: 0.86))
                    .help("试听 \(opt.name)")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(pal.primary.opacity(0.18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(pal.primary.opacity(0.58), lineWidth: 0.8)
                            )
                            .shadow(color: pal.glow.opacity(0.22), radius: 6, y: 1)
                            .matchedGeometryEffect(id: "voicePill", in: islandNS)
                    }
                }
            }
        }
        .padding(5)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.035))
        )
    }

    private func preferenceChip(
        symbol: String,
        title: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                action()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOn ? vm.accentColor : Color.white.opacity(0.48))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isOn ? .white : Color.white.opacity(0.58))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 31)
            .background(
                Capsule()
                    .fill(isOn ? vm.accentColor.opacity(0.16) : Color.white.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isOn ? vm.accentColor.opacity(0.46) : Color.clear, lineWidth: 0.75)
            )
        }
        .buttonStyle(SpringPillButtonStyle(hoverScale: 1.02, pressScale: 0.95))
    }

    private func footerAction(
        _ title: String,
        isDestructive: Bool = false,
        isHighlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isHighlighted ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(
                    isDestructive
                        ? Color(red: 0.98, green: 0.45, blue: 0.42).opacity(0.92)
                        : Color.white.opacity(isHighlighted ? 1 : 0.68)
                )
                .padding(.horizontal, isHighlighted ? 9 : 0)
                .frame(maxWidth: isHighlighted ? nil : .infinity)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHighlighted ? vm.accentColor.opacity(0.32) : Color.white.opacity(0.001))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SpringPillButtonStyle(hoverScale: 1.04, pressScale: 0.92))
    }

    private func shortDesc(_ raw: String) -> String {
        raw.split(separator: "·").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? raw
    }
}
