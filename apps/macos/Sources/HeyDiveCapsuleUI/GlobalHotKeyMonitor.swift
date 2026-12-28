import Carbon.HIToolbox
import Foundation

/// Global hotkey monitor powered by Carbon `RegisterEventHotKey`.
/// Registers both `⌥Space` (toggle live call) and `⌥D` (voice dictation push-to-talk / toggle)
/// without requiring macOS Accessibility permission.
public final class GlobalHotKeyMonitor {
    public var onTrigger: (() -> Void)?
    public var onDictationKeyDown: (() -> Void)?
    public var onDictationKeyUp: (() -> Void)?

    private var callHotKeyRef: EventHotKeyRef?
    private var dictateHotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isRegistered = false

    private static weak var sharedInstance: GlobalHotKeyMonitor?

    public init() {
        GlobalHotKeyMonitor.sharedInstance = self
    }

    public func start() {
        guard !isRegistered else { return }
        var eventSpecs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let callback: EventHandlerUPP = { _, eventRef, _ in
            guard let eventRef = eventRef else { return noErr }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard err == noErr else { return noErr }
            let kind = GetEventKind(eventRef)
            DispatchQueue.main.async {
                guard let inst = GlobalHotKeyMonitor.sharedInstance else { return }
                if hkID.id == 1 && kind == UInt32(kEventHotKeyPressed) {
                    inst.onTrigger?()
                } else if hkID.id == 2 {
                    if kind == UInt32(kEventHotKeyPressed) {
                        inst.onDictationKeyDown?()
                    } else if kind == UInt32(kEventHotKeyReleased) {
                        inst.onDictationKeyUp?()
                    }
                }
            }
            return noErr
        }
        var handler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            eventSpecs.count,
            &eventSpecs,
            nil,
            &handler
        )
        guard installStatus == noErr else { return }
        self.handlerRef = handler

        let callID = EventHotKeyID(signature: OSType(0x48445643), id: 1) // 'HDVC'
        var cRef: EventHotKeyRef?
        let cStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            callID,
            GetApplicationEventTarget(),
            0,
            &cRef
        )
        if cStatus == noErr {
            self.callHotKeyRef = cRef
        }

        let dictateID = EventHotKeyID(signature: OSType(0x48445643), id: 2)
        var dRef: EventHotKeyRef?
        let dStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_D),
            UInt32(optionKey),
            dictateID,
            GetApplicationEventTarget(),
            0,
            &dRef
        )
        if dStatus == noErr {
            self.dictateHotKeyRef = dRef
        }

        isRegistered = (callHotKeyRef != nil || dictateHotKeyRef != nil)
    }

    public func stop() {
        if let ref = callHotKeyRef {
            UnregisterEventHotKey(ref)
            callHotKeyRef = nil
        }
        if let ref = dictateHotKeyRef {
            UnregisterEventHotKey(ref)
            dictateHotKeyRef = nil
        }
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
        isRegistered = false
    }

    deinit {
        stop()
    }
}
