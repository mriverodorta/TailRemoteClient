import AppKit
import ApplicationServices
import Carbon.HIToolbox

// The capture path handles physical transitions. It never translates them to
// text or generates events in the local event stream.
struct CapturedKeyboard {
    struct Stroke: Equatable {
        let code: UInt16
        let down: Bool
        let mods: UInt8
        var repeated = false
    }

    enum Action: Equatable {
        case pass, release, send([Stroke])
    }

    // This Mac's Raycast Caps Lock mapping uses the F20 HID usage.
    var mapF20 = true
    private(set) var hyper = false
    private var held = Set<UInt16>()
    // Physical left and right modifiers and synthetic left modifiers can overlap.
    private var synthetic = Set<UInt16>()
    private static let hyperKeys: [UInt16] = [59, 58, 56, 55]

    mutating func route(_ type: CGEventType, code: UInt16, flags: NSEvent.ModifierFlags,
                        repeated: Bool = false, switching: Bool = false) -> Action {
        let mods = flags.intersection([.control, .command, .option, .shift])
        if type == .keyDown && code == ShortcutChoice.capture.code && mods == [.control, .option, .shift] && !hyper {
            return repeated ? .send([]) : .release
        }
        // Preserve the system's emergency exit.
        if type == .keyDown && code == 53 && mods == [.command, .option] && !hyper { return .pass }
        // Swallow captured keys during a display change, with no delayed replay.
        if switching, Keyboard.keys[code] != nil || (mapF20 && code == 90) { return .send([]) }
        if mapF20, code == 90, type == .keyDown || type == .keyUp {
            guard hyper != (type == .keyDown) else { return .send([]) }
            hyper = type == .keyDown
            var bits = flags.wireBits | (hyper ? 0 : 15)
            var strokes = [Stroke]()
            for key in hyper ? Self.hyperKeys : Self.hyperKeys.reversed() {
                guard let flag = Keyboard.modifiers[key] else { continue }
                if hyper {
                    guard !flags.contains(flag) else { continue }
                    synthetic.insert(key)
                    bits |= flag.wireBits
                } else {
                    guard synthetic.remove(key) != nil, !held.contains(key) else { continue }
                    if !flags.contains(flag) { bits &= ~flag.wireBits }
                }
                strokes.append(Stroke(code: key, down: hyper, mods: bits))
            }
            return .send(strokes)
        }
        guard Keyboard.keys[code] != nil else { return .pass }
        let down: Bool
        switch type {
        case .flagsChanged:
            guard let flag = Keyboard.modifiers[code] else { return .pass }
            down = flags.contains(flag) && !held.contains(code)
        case .keyDown: down = true
        case .keyUp: down = false
        default: return .pass
        }
        if down { held.insert(code) }
        else if held.remove(code) == nil { return .pass } // Already held when capture began.
        if hyper, let flag = Keyboard.modifiers[code], flag.wireBits & 15 != 0 {
            if synthetic.contains(code) { return .send([]) }
            if !down, !flags.contains(flag), let left = Self.hyperKeys.first(where: { Keyboard.modifiers[$0] == flag }),
               synthetic.insert(left).inserted {
                if left == code { return .send([]) }
                return .send([Stroke(code: left, down: true, mods: flags.wireBits | 15),
                              Stroke(code: code, down: false, mods: flags.wireBits | 15)])
            }
        }
        let bits = flags.wireBits | (hyper ? 15 : 0)
        return .send([Stroke(code: code, down: down, mods: bits, repeated: repeated)])
    }
}

@MainActor final class KeyboardCapture {
    private weak var stage: StageView?
    private final class Tap {
        let port: CFMachPort
        init(_ port: CFMachPort) { self.port = port }
        deinit { CFMachPortInvalidate(port) }
    }
    private var tapOwner: Tap?
    private var source: CFRunLoopSource?
    private var keyboard = CapturedKeyboard()
    private let gestures = SpaceGestureCapture()
    private(set) var capturingGestures = false

    enum Failure: String, Error {
        case permission = "Allow TailRemote Client in Privacy & Security, then try again."
        case secure = "Secure Input is active. Remote shortcuts are off."
        case unavailable = "Keyboard capture unavailable. Remote shortcuts are off."
        case focus = "Focus the viewer and try again."
        case interrupted = "Keyboard capture stopped. Remote shortcuts are off."
    }

    func start(in stage: StageView, promptForPermission: Bool) throws {
        guard AXIsProcessTrusted() else {
            if promptForPermission {
                let prompt = ["AXTrustedCheckOptionPrompt": true]
                _ = AXIsProcessTrustedWithOptions(prompt as CFDictionary)
            }
            throw Failure.permission
        }
        guard stage.canCapture else { throw Failure.focus }
        guard !IsSecureEventInputEnabled() else { throw Failure.secure }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) {
            $0 | (1 << $1.rawValue)
        }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            // The source below is attached only to the main run loop.
            let consumed = MainActor.assumeIsolated {
                Unmanaged<KeyboardCapture>.fromOpaque(context).takeUnretainedValue().receive(type, event)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        func makeTap(_ location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: mask, callback: callback,
                              userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        // Raycast handles its Hyper key at the HID stage. A session filter
        // cannot see keys consumed at that earlier stage. Ask macOS for the
        // earliest public tap it permits under the current user's permissions.
        let hidTap = makeTap(.cghidEventTap)
        guard let tap = hidTap ?? makeTap(.cgSessionEventTap) else { throw Failure.unavailable }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            throw Failure.unavailable
        }
        // Snapshot for this capture. stop() releases all synthetic modifiers
        // before a different mapping can become active.
        keyboard.mapF20 = !UserDefaults.standard.bool(forKey: "literalF20")
        self.stage = stage
        tapOwner = Tap(tap)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else { stop(); throw Failure.unavailable }
        sessionOnly = hidTap == nil
        capturingGestures = gestures.start(stage, keyboardAtHID: !sessionOnly)
    }

    func resetHeldInput() {
        let mapping = keyboard.mapF20
        keyboard = CapturedKeyboard()
        keyboard.mapF20 = mapping
        gestures.cancelSwipe()
    }

    func transfer(to stage: StageView) {
        resetHeldInput()
        self.stage = stage
        if capturingGestures { gestures.transfer(to: stage) }
    }

    private(set) var sessionOnly = false

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard let stage, stage.capturesShortcuts else { return false }
        guard type != .tapDisabledByTimeout, type != .tapDisabledByUserInput,
              !IsSecureEventInputEnabled() else {
            stage.stopCapture(.interrupted)
            return false
        }
        let desktop = stage.desktop
        guard desktop.captureReady else {
            stage.stopCapture()
            return false
        }
        guard stage.canCapture else {
            stage.pauseCapture()
            return false
        }
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if type == .keyDown, ViewerVisibility.shared.intercept(code, flags: flags, hyper: keyboard.hyper,
                                                               repeated: repeated) { return true }
        if type == .keyDown, !keyboard.hyper,
           desktop.stage?.session?.readout.displayShortcut(code, flags: flags, repeated: repeated) == true {
            return true
        }
        switch keyboard.route(type, code: code, flags: flags, repeated: repeated, switching: desktop.switchingDisplay) {
        case .pass: return false
        case .release:
            stage.stopCapture()
            return true
        case .send(let strokes):
            for stroke in strokes { desktop.sendKey(stroke) }
            return true
        }
    }

    func stop() {
        gestures.stop()
        capturingGestures = false
        if let tapOwner { CGEvent.tapEnable(tap: tapOwner.port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        tapOwner = nil
        sessionOnly = false
        stage = nil
        keyboard = CapturedKeyboard()
    }

}
