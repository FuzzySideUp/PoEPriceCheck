import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hid

/// Keyboard tap at the HID level. Sees keys before apps that grab the keyboard (Chrome's fullscreen Keyboard
/// Lock used by GeForce NOW in the browser, games under CrossOver), which swallow Carbon hotkeys. Needs Input
/// Monitoring. With Accessibility as well it's an active tap that swallows the hotkey itself (and nothing else),
/// so a game running on this Mac doesn't also get ⌃D (PoE 2 walks right on D); otherwise it only listens.
/// It never injects events.
final class KeyTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onKey: (UInt32, CGEventFlags) -> Void
    private let shouldSwallow: (UInt32, CGEventFlags) -> Bool
    /// Keys whose keyDown was swallowed: their keyUp is swallowed too.
    private var swallowed = Set<UInt32>()
    /// Active (can swallow) or listen-only.
    let isActive: Bool

    static var hasPermission: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }
    @discardableResult static func requestPermission() -> Bool { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }

    /// Accessibility, needed to swallow the hotkey.
    static var canSwallow: Bool { AXIsProcessTrusted() }
    static func requestSwallowPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
    }

    init?(shouldSwallow: @escaping (UInt32, CGEventFlags) -> Bool, onKey: @escaping (UInt32, CGEventFlags) -> Void) {
        self.onKey = onKey
        self.shouldSwallow = shouldSwallow
        isActive = Self.canSwallow
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                          options: isActive ? .defaultTap : .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<KeyTap>.fromOpaque(refcon).takeUnretainedValue()
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            case .keyDown:
                let flags = event.flags
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat { DispatchQueue.main.async { me.onKey(code, flags) } }
                if me.isActive, me.swallowed.contains(code) || me.shouldSwallow(code, flags) {
                    me.swallowed.insert(code)
                    return nil
                }
            case .keyUp:
                if me.swallowed.remove(code) != nil { return nil }
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: refcon) else { return nil }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    /// Does a key event match a Carbon-style combo (exact modifiers)?
    static func matches(_ combo: HotKey.Combo, keyCode: UInt32, flags: CGEventFlags) -> Bool {
        guard keyCode == combo.keyCode else { return false }
        var want: CGEventFlags = []
        if combo.modifiers & UInt32(controlKey) != 0 { want.insert(.maskControl) }
        if combo.modifiers & UInt32(optionKey) != 0 { want.insert(.maskAlternate) }
        if combo.modifiers & UInt32(shiftKey) != 0 { want.insert(.maskShift) }
        if combo.modifiers & UInt32(cmdKey) != 0 { want.insert(.maskCommand) }
        let have = flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand])
        return have == want
    }
}
