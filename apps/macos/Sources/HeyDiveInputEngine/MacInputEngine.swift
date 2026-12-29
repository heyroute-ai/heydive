import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import HeyDiveCore
import HeyDiveOverlayKit

public final class MacInputEngine {
    public static let syntheticEventTag: Int64 = 0x4844_4956 // "HDIV"

    public var courtesyPolicy: CourtesyPolicy
    public var onCourtesyYield: ((TimeInterval) -> Void)?
    public var onSafetyBlocked: ((String) -> Void)?

    private var heldModifiers: Set<String> = []
    private var heldKeys: Set<CGKeyCode> = []
    private var heldMouseButton: CGMouseButton?
    private var humanQuietUntil: TimeInterval = 0
    private var globalMonitor: Any?
    private let stateLock = NSLock()

    private let modFlags: [String: CGEventFlags] = [
        "shift": .maskShift, "ctrl": .maskControl, "control": .maskControl,
        "option": .maskAlternate, "alt": .maskAlternate,
        "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "super": .maskCommand,
        "fn": .maskSecondaryFn
    ]

    private let keycodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, " ": 49,
        "`": 50, "backspace": 51, "delete": 51, "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "home": 115, "pageup": 116, "page_up": 116, "forwarddelete": 117, "forward_delete": 117, "end": 119,
        "pagedown": 121, "page_down": 121,
        "left": 123, "arrowleft": 123, "right": 124, "arrowright": 124,
        "down": 125, "arrowdown": 125, "up": 126, "arrowup": 126
    ]

    public init(courtesyPolicy: CourtesyPolicy = CourtesyPolicy()) {
        self.courtesyPolicy = courtesyPolicy
    }

    deinit {
        stopCourtesyMonitor()
    }

    public func startCourtesyMonitor() {
        guard globalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .rightMouseDown,
            .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] ev in
            guard let self = self else { return }
            if let cg = ev.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
                return
            }
            let quiet: TimeInterval
            switch ev.type {
            case .keyDown:
                quiet = self.courtesyPolicy.keyboardQuietPeriodSeconds
            case .leftMouseDown, .rightMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged:
                quiet = self.courtesyPolicy.clickQuietPeriodSeconds
            default:
                quiet = self.courtesyPolicy.pointerQuietPeriodSeconds
            }
            guard quiet > 0 else { return }
            let until = ProcessInfo.processInfo.systemUptime + quiet
            self.stateLock.lock()
            if until > self.humanQuietUntil {
                self.humanQuietUntil = until
            }
            self.stateLock.unlock()
        }
    }

    public func stopCourtesyMonitor() {
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
    }

    /// Returns `false` when the command was cancelled while waiting.
    private func waitOutHumanQuietPeriodIfNeeded(_ token: CancelToken) -> Bool {
        stateLock.lock()
        let remaining = humanQuietUntil - ProcessInfo.processInfo.systemUptime
        stateLock.unlock()
        if remaining > 0.02 {
            let clamped = min(1.2, remaining)
            onCourtesyYield?(clamped)
            return token.sleep(clamped)
        }
        return !token.isCancelled
    }

    public func releaseAll() {
        if let btn = heldMouseButton {
            let pt = currentCursor()
            let upType: CGEventType = (btn == .right) ? .rightMouseUp : (btn == .center ? .otherMouseUp : .leftMouseUp)
            postMouse(upType, at: pt, button: btn, clicks: 1)
            heldMouseButton = nil
        }
        for code in heldKeys {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
            }
        }
        heldKeys.removeAll()
        heldModifiers.removeAll()
    }

    public var activeModifiersList: [String] { Array(heldModifiers).sorted() }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let opts = [key: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    public static func screenSize() -> CGSize {
        CGDisplayBounds(CGMainDisplayID()).size
    }

    private func toNum(_ any: Any?, fallback: CGFloat = 0) -> CGFloat {
        guard let any = any else { return fallback }
        if let n = any as? NSNumber { return CGFloat(n.doubleValue) }
        if let s = any as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return CGFloat(d) }
        if let dict = any as? [String: Any] {
            for k in ["value", "absolute", "px", "pixels", "x", "y", "ms", "seconds", "amount"] {
                if let v = dict[k] { return toNum(v, fallback: fallback) }
            }
        }
        return fallback
    }

    public func parsePointItem(_ item: Any?, vw: CGFloat, vh: CGFloat) -> CGPoint? {
        guard let item = item else { return nil }
        if let arr = item as? [Any], arr.count >= 2 {
            return mapPoint(x: toNum(arr[0]), y: toNum(arr[1]), vw: vw, vh: vh)
        }
        if let dict = item as? [String: Any], dict["x"] != nil, dict["y"] != nil {
            return mapPoint(x: toNum(dict["x"]), y: toNum(dict["y"]), vw: vw, vh: vh)
        }
        if let str = item as? String, str.contains(",") {
            let parts = str.split(separator: ",", maxSplits: 1)
            if parts.count == 2 {
                return mapPoint(x: toNum(String(parts[0])), y: toNum(String(parts[1])), vw: vw, vh: vh)
            }
        }
        return nil
    }

    public func mapPoint(x: CGFloat, y: CGFloat, vw: CGFloat, vh: CGFloat) -> CGPoint {
        let s = Self.screenSize()
        let px = (vw > 0 && vh > 0) ? (x / vw * s.width) : x
        let py = (vw > 0 && vh > 0) ? (y / vh * s.height) : y
        return CGPoint(x: max(0, min(s.width - 1, px)), y: max(0, min(s.height - 1, py)))
    }

    private func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func resolveAxis(_ raw: Any?, cur: CGFloat, picSpan: CGFloat, screenSpan: CGFloat) -> CGFloat {
        if let dict = raw as? [String: Any] {
            if let rel = dict["relative"] ?? dict["delta"] ?? dict["offset"] {
                return max(0, min(screenSpan - 1, cur + toNum(rel)))
            }
            if let absVal = dict["absolute"] ?? dict["value"] ?? dict["px"] {
                let v = toNum(absVal)
                let mapped = picSpan > 0 ? (v / picSpan * screenSpan) : v
                return max(0, min(screenSpan - 1, mapped))
            }
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("+") || trimmed.hasPrefix("-"), let d = Double(trimmed) {
                return max(0, min(screenSpan - 1, cur + CGFloat(d)))
            }
        }
        let v = toNum(raw)
        let mapped = picSpan > 0 ? (v / picSpan * screenSpan) : v
        return max(0, min(screenSpan - 1, mapped))
    }

    private func extractXY(_ cmd: [String: Any], vw: CGFloat, vh: CGFloat) -> CGPoint? {
        if cmd["x"] != nil && cmd["y"] != nil {
            let cur = currentCursor()
            let s = Self.screenSize()
            let px = resolveAxis(cmd["x"], cur: cur.x, picSpan: vw, screenSpan: s.width)
            let py = resolveAxis(cmd["y"], cur: cur.y, picSpan: vh, screenSpan: s.height)
            return CGPoint(x: px, y: py)
        }
        for key in ["position", "point", "pos", "coord", "coordinates", "target", "location"] {
            if let p = parsePointItem(cmd[key], vw: vw, vh: vh) { return p }
        }
        return nil
    }

    private func combinedFlags(_ extra: [String] = []) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in heldModifiers.union(extra.map { $0.lowercased() }) {
            if let bit = modFlags[m] { f.insert(bit) }
        }
        return f
    }

    private func postMouse(_ type: CGEventType, at pt: CGPoint, button: CGMouseButton = .left, clicks: Int64 = 0, flags: CGEventFlags = []) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: button) else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        if clicks > 0 { ev.setIntegerValueField(.mouseEventClickState, value: clicks) }
        if !flags.isEmpty { ev.flags = flags }
        ev.post(tap: .cghidEventTap)
    }

    private func pressKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        let modPairs: [(CGEventFlags, CGKeyCode)] = [
            (.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59)
        ]
        var cur: CGEventFlags = []
        var pressedMods: [CGKeyCode] = []
        for (bit, vk) in modPairs where flags.contains(bit) {
            cur.insert(bit)
            pressedMods.append(vk)
            if let mev = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true) {
                mev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                mev.flags = cur
                mev.post(tap: .cghidEventTap)
            }
            usleep(6_000)
        }
        for down in [true, false] {
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
            usleep(10_000)
        }
        for vk in pressedMods.reversed() {
            if let mev = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                mev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                mev.flags = []
                mev.post(tap: .cghidEventTap)
            }
            usleep(6_000)
        }
    }

    private func typeUnicode(_ text: String, _ token: CancelToken) {
        let src = CGEventSource(stateID: .hidSystemState)
        for ch in text {
            if token.isCancelled { return }
            if ch == "\n" || ch == "\r" { pressKey(36); continue }
            if ch == "\t" { pressKey(48); continue }
            let utf16 = Array(String(ch).utf16)
            for down in [true, false] {
                if let ev = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) {
                    ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                    ev.flags = []
                    ev.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    ev.post(tap: .cghidEventTap)
                }
            }
            usleep(8_000)
        }
    }

    private func isFrontmostHighRiskBlocked() -> String? {
        guard courtesyPolicy.guardHighRiskApps else { return nil }
        let front = NSWorkspace.shared.frontmostApplication
        if HighRiskAppRegistry.isProtected(bundleIdentifier: front?.bundleIdentifier) {
            return front?.localizedName ?? front?.bundleIdentifier ?? "Protected Application"
        }
        return nil
    }

    /// Executes canvas annotation commands on main thread.
    public func executeCanvasCommand(cmd: [String: Any], vw: CGFloat, vh: CGFloat, overlay: AnnotationCanvasView) -> Bool {
        let ctype = (cmd["type"] as? String) ?? ""
        let color = AnnotationCanvasView.parseColor(cmd["color"] as? String)
        let width = toNum(cmd["size"] ?? cmd["width"], fallback: 4)
        let rawPts = (cmd["points"] as? [Any]) ?? []
        let pts = rawPts.compactMap { parsePointItem($0, vw: vw, vh: vh) }

        switch ctype {
        case "computer.annotations.clear", "computer.clear":
            overlay.clearAll()
            return true
        case "computer.box", "computer.fill":
            if pts.count >= 2 {
                let minX = min(pts[0].x, pts[1].x)
                let minY = min(pts[0].y, pts[1].y)
                let rect = CGRect(x: minX, y: minY, width: abs(pts[1].x - pts[0].x), height: abs(pts[1].y - pts[0].y))
                overlay.addShape(OverlayShape(kind: .box(rect: rect, filled: ctype == "computer.fill"), color: color, lineWidth: max(2, width)))
            } else if let origin = parsePointItem(cmd["origin"], vw: vw, vh: vh) ?? extractXY(cmd, vw: vw, vh: vh) {
                let s = Self.screenSize()
                let rw = vw > 0 ? toNum(cmd["w"] ?? cmd["box_width"], fallback: 120) / vw * s.width : 120
                let rh = vh > 0 ? toNum(cmd["h"] ?? cmd["box_height"], fallback: 64) / vh * s.height : 64
                overlay.addShape(OverlayShape(kind: .box(rect: CGRect(x: origin.x, y: origin.y, width: rw, height: rh), filled: ctype == "computer.fill"), color: color, lineWidth: max(2, width)))
            }
            return true
        case "computer.line":
            let pFrom = parsePointItem(cmd["from"], vw: vw, vh: vh) ?? pts.first
            let pTo = parsePointItem(cmd["to"], vw: vw, vh: vh) ?? (pts.count >= 2 ? pts[1] : nil)
            if let a = pFrom, let b = pTo {
                let arrow = (cmd["arrow"] as? Bool) ?? true
                overlay.addShape(OverlayShape(kind: .line(from: a, to: b, arrowHead: arrow), color: color, lineWidth: max(2.5, width)))
            }
            return true
        case "computer.arc":
            if let center = parsePointItem(cmd["center"], vw: vw, vh: vh) ?? extractXY(cmd, vw: vw, vh: vh) {
                let radius = max(12, toNum(cmd["radius"], fallback: 36))
                let sDeg = toNum(cmd["start_degrees"], fallback: 0)
                let eDeg = toNum(cmd["end_degrees"], fallback: 360)
                overlay.addShape(OverlayShape(kind: .arc(center: center, radius: radius, startDegrees: sDeg, endDegrees: eDeg), color: color, lineWidth: max(2.5, width)))
            }
            return true
        case "computer.polyline":
            if pts.count >= 2 {
                let closed = (cmd["closed"] as? Bool) ?? false
                overlay.addShape(OverlayShape(kind: .polyline(points: pts, closed: closed), color: color, lineWidth: max(2.5, width)))
            }
            return true
        case "computer.ink":
            let tool = ((cmd["tool"] as? String) ?? "pen").lowercased()
            var strokePts = pts
            if strokePts.isEmpty, let single = extractXY(cmd, vw: vw, vh: vh) {
                strokePts = [single]
            }
            if tool == "eraser" || tool == "erase" {
                overlay.erase(near: strokePts, radius: max(22, width))
            } else if tool.hasPrefix("text") || tool == "label" {
                let rawText = (cmd["text"] as? String) ?? ""
                let isAppend = (cmd["append"] as? Bool) == true || ((cmd["op"] as? String) == "append")
                let trimmed = isAppend ? rawText : rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let pt = strokePts.first ?? CGPoint(x: Self.screenSize().width - 460, y: 148)
                    overlay.upsertCard(point: pt, text: trimmed, color: color, fontSize: max(15, width), append: isAppend)
                }
            } else if tool == "bg" {
                if !strokePts.isEmpty {
                    overlay.addStroke(OverlayStroke(points: strokePts, color: color, lineWidth: max(18, min(140, width)), isHighlighter: true))
                }
            } else if !strokePts.isEmpty {
                let penWidth: CGFloat = {
                    switch tool {
                    case "pen3": return 3.2
                    case "pen5": return 5.0
                    case "pen7": return 7.2
                    default: return max(2.8, min(18, width))
                    }
                }()
                overlay.addStroke(OverlayStroke(points: strokePts, color: color, lineWidth: penWidth, isHighlighter: false))
            }
            return true
        default:
            return false
        }
    }

    public static func isCanvasClearType(_ ctype: String) -> Bool {
        ctype == "computer.annotations.clear" || ctype == "computer.clear"
    }

    public static func isCanvasCommandType(_ ctype: String) -> Bool {
        switch ctype {
        case "computer.ink", "computer.annotations.clear", "computer.clear",
             "computer.box", "computer.fill", "computer.line", "computer.arc", "computer.polyline":
            return true
        default:
            return false
        }
    }

    /// Runs one command to completion, or until `token` is cancelled. A cancelled drag still lets go
    /// of the mouse button.
    public func executeInputCommand(cmd: [String: Any], vw: CGFloat, vh: CGFloat, overlay: AnnotationCanvasView?, allowInput: Bool, token: CancelToken) -> Bool {
        let ctype = (cmd["type"] as? String) ?? ""

        if ctype == "computer.sleep" || ctype == "computer.wait" {
            let sec = cmd["seconds"] != nil ? toNum(cmd["seconds"]) : (toNum(cmd["ms"], fallback: 32) / 1000.0)
            let clamped = max(0, min(3.0, Double(sec)))
            if clamped > 0 { token.sleep(clamped) }
            return true
        }

        if ctype == "computer.safety.started" || ctype == "computer.safety.finished"
            || ctype == "computer.label.updated" || ctype == "computer.confirm.cancel"
            || ctype == "computer.inspect" {
            return true
        }

        guard allowInput else { return true }

        // Fail loudly when Accessibility permission is missing instead of reporting fake success.
        if ctype != "computer.launch" && !Self.isAccessibilityTrusted(prompt: false) {
            return false
        }

        guard waitOutHumanQuietPeriodIfNeeded(token) else { return false }

        // Guard keyboard/text/click injection into high-risk apps (password managers & terminals) when safety guard is enabled
        if ["computer.text", "computer.press", "computer.hotkey", "computer.key", "computer.key_hold", "computer.click"].contains(ctype),
           let blockedApp = isFrontmostHighRiskBlocked() {
            onSafetyBlocked?(blockedApp)
            return false
        }

        if ctype == "computer.hold" || ctype == "computer.key_hold" {
            let k = ((cmd["key"] as? String) ?? (cmd["name"] as? String) ?? (cmd["character"] as? String) ?? "").lowercased()
            if modFlags[k] != nil { heldModifiers.insert(k); return true }
            if let code = keycodes[k], !heldKeys.contains(code),
               let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                let fl = combinedFlags()
                if !fl.isEmpty { ev.flags = fl }
                ev.post(tap: .cghidEventTap)
                heldKeys.insert(code)
            }
            return true
        }

        if ctype == "computer.release" || ctype == "computer.key_release" || ctype == "computer.mouse_button_release" {
            let k = ((cmd["key"] as? String) ?? (cmd["name"] as? String) ?? (cmd["character"] as? String) ?? "").lowercased()
            if k.isEmpty || ctype == "computer.mouse_button_release" {
                releaseAll()
                return true
            }
            if modFlags[k] != nil { heldModifiers.remove(k); return true }
            if let code = keycodes[k], let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
                heldKeys.remove(code)
            }
            return true
        }

        if ctype == "computer.move" {
            let pt = extractXY(cmd, vw: vw, vh: vh) ?? currentCursor()
            CGWarpMouseCursorPosition(pt)
            if let btn = heldMouseButton {
                let dragType: CGEventType = (btn == .right) ? .rightMouseDragged : (btn == .center ? .otherMouseDragged : .leftMouseDragged)
                postMouse(dragType, at: pt, button: btn, clicks: 1, flags: combinedFlags())
            } else {
                postMouse(.mouseMoved, at: pt, flags: combinedFlags())
            }
            return true
        }

        if ctype == "computer.click" {
            let explicitPt = extractXY(cmd, vw: vw, vh: vh)
            let pt = explicitPt ?? currentCursor()
            let btnStr = ((cmd["button"] as? String) ?? "left").lowercased()
            let clicks = max(1, Int64(toNum(cmd["clicks"] ?? cmd["click_count"], fallback: 1)))
            let extraMods = (cmd["modifiers"] as? [String]) ?? []
            let fl = combinedFlags(extraMods)
            let (downType, upType, btn): (CGEventType, CGEventType, CGMouseButton) = {
                switch btnStr {
                case "right": return (.rightMouseDown, .rightMouseUp, .right)
                case "middle": return (.otherMouseDown, .otherMouseUp, .center)
                default: return (.leftMouseDown, .leftMouseUp, .left)
                }
            }()
            if explicitPt != nil {
                CGWarpMouseCursorPosition(pt)
                postMouse(.mouseMoved, at: pt, button: btn, flags: fl)
                usleep(12_000)
            }
            if let overlay = overlay {
                DispatchQueue.main.async {
                    overlay.fadeOutForDesktopAction()
                    overlay.showClickRipple(at: pt)
                }
            }
            for i in 1...clicks where !token.isCancelled {
                postMouse(downType, at: pt, button: btn, clicks: i, flags: fl)
                usleep(16_000)
                postMouse(upType, at: pt, button: btn, clicks: i, flags: fl)
                usleep(16_000)
            }
            return true
        }

        if ctype == "computer.drag" || ctype == "computer.mouse_button_hold" {
            let rawPath = (cmd["path"] as? [Any]) ?? (cmd["points"] as? [Any]) ?? []
            if rawPath.isEmpty && cmd["end_x"] == nil && cmd["end_y"] == nil {
                let btnStr = ((cmd["button"] as? String) ?? "left").lowercased()
                let btn: CGMouseButton = (btnStr == "right") ? .right : (btnStr == "middle" ? .center : .left)
                if heldMouseButton != btn {
                    let pt = extractXY(cmd, vw: vw, vh: vh) ?? currentCursor()
                    if extractXY(cmd, vw: vw, vh: vh) != nil { CGWarpMouseCursorPosition(pt) }
                    let downType: CGEventType = (btn == .right) ? .rightMouseDown : (btn == .center ? .otherMouseDown : .leftMouseDown)
                    postMouse(downType, at: pt, button: btn, clicks: 1, flags: combinedFlags())
                    heldMouseButton = btn
                }
                return true
            }
            let pts = rawPath.compactMap { parsePointItem($0, vw: vw, vh: vh) }
            if pts.count >= 2 {
                CGWarpMouseCursorPosition(pts[0])
                postMouse(.leftMouseDown, at: pts[0], clicks: 1)
                usleep(18_000)
                var end = pts[0]
                for p in pts.dropFirst() where !token.isCancelled {
                    end = p
                    CGWarpMouseCursorPosition(p)
                    postMouse(.leftMouseDragged, at: p, clicks: 1)
                    usleep(14_000)
                }
                postMouse(.leftMouseUp, at: end, clicks: 1)
                return true
            }
            let p0 = mapPoint(x: toNum(cmd["start_x"] ?? cmd["x"]), y: toNum(cmd["start_y"] ?? cmd["y"]), vw: vw, vh: vh)
            let p1 = mapPoint(x: toNum(cmd["end_x"], fallback: p0.x), y: toNum(cmd["end_y"], fallback: p0.y), vw: vw, vh: vh)
            CGWarpMouseCursorPosition(p0)
            postMouse(.leftMouseDown, at: p0, clicks: 1)
            usleep(20_000)
            CGWarpMouseCursorPosition(p1)
            postMouse(.leftMouseDragged, at: p1, clicks: 1)
            usleep(20_000)
            postMouse(.leftMouseUp, at: p1, clicks: 1)
            return true
        }

        if ctype == "computer.scroll" {
            if let overlay = overlay {
                DispatchQueue.main.async { overlay.fadeOutForDesktopAction() }
            }
            if let pt = extractXY(cmd, vw: vw, vh: vh) {
                CGWarpMouseCursorPosition(pt)
                postMouse(.mouseMoved, at: pt)
            }
            let dx = Int32(toNum(cmd["delta_x"] ?? cmd["dx"]).rounded())
            let dy = Int32(toNum(cmd["delta_y"] ?? cmd["dy"]).rounded())
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
            }
            return true
        }

        if ctype == "computer.text" {
            if let text = cmd["text"] as? String { typeUnicode(text, token) }
            return true
        }

        if ctype == "computer.press" || ctype == "computer.hotkey" || ctype == "computer.key" {
            if let overlay = overlay {
                DispatchQueue.main.async { overlay.fadeOutForDesktopAction() }
            }
            let rawKey = (cmd["name"] as? String) ?? (cmd["key"] as? String) ?? (cmd["character"] as? String) ?? (cmd["hotkey"] as? String) ?? ""
            let key = rawKey.lowercased()
            let extraMods = (cmd["modifiers"] as? [String]) ?? []
            if key == "spotlight" {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", "Spotlight"]
                try? proc.run()
                usleep(160_000)
                return true
            }
            if key == "show_desktop" { pressKey(103); return true }
            if key == "space_left" { pressKey(123, flags: .maskControl); return true }
            if key == "space_right" { pressKey(124, flags: .maskControl); return true }
            if let code = keycodes[key] {
                pressKey(code, flags: combinedFlags(extraMods))
                return true
            }
            if !rawKey.isEmpty && rawKey.count == 1 {
                typeUnicode(rawKey, token)
                return true
            }
            return false
        }

        if ctype == "computer.launch" {
            if let overlay = overlay {
                DispatchQueue.main.async { overlay.fadeOutForDesktopAction() }
            }
            let app = ((cmd["app"] as? String) ?? (cmd["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            if !app.isEmpty {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", app]
                try? proc.run()
                return true
            }
            return false
        }

        return true
    }

    /// Pastes transcribed dictation text directly at the current cursor across any foreground app
    /// via clipboard + synthetic `⌘V`, then restores the user's previous clipboard text after 220ms.
    /// Returns `true` if pasted directly; returns `false` if Accessibility is missing (text stays on clipboard).
    public func pasteTextAtCursor(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        let previousString = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)

        guard Self.isAccessibilityTrusted(prompt: false) else {
            return false
        }

        // Send Command+V (keyCode 9 = 'v')
        let src = CGEventSource(stateID: .hidSystemState)
        if let kd = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
           let ku = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false) {
            kd.flags = .maskCommand
            ku.flags = .maskCommand
            kd.post(tap: .cghidEventTap)
            ku.post(tap: .cghidEventTap)
        }

        if let prev = previousString {
            let expectedChangeCount = pb.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                if NSPasteboard.general.changeCount == expectedChangeCount {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(prev, forType: .string)
                }
            }
        }
        return true
    }
}
