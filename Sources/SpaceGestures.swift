import AppKit
import Carbon.HIToolbox

enum SpaceAction: String, CaseIterable {
    case previous = "Previous Space"
    case next = "Next Space"
    case overview = "Mission Control"
    case windows = "App Exposé"

    var symbol: String {
        switch self {
        case .previous: return "chevron.left"
        case .next: return "chevron.right"
        case .overview: return "rectangle.3.group"
        case .windows: return "macwindow.on.rectangle"
        }
    }

    var key: String {
        switch self {
        case .previous: return "ArrowLeft"
        case .next: return "ArrowRight"
        case .overview: return "ArrowUp"
        case .windows: return "ArrowDown"
        }
    }

    static func shortcut(_ code: UInt16, modifiers: UInt8) -> Self? {
        guard modifiers & 15 == 2 else { return nil }
        switch code {
        case 123: return .previous
        case 124: return .next
        case 125: return .windows
        case 126: return .overview
        default: return nil
        }
    }
}

// WindowServer classifies Spaces and Mission Control before AppKit gets a
// swipe. These fields are undocumented. Only accept a known Dock swipe.
// No raw contacts, scroll events, pinches or local event synthesis.
struct SpaceSwipe {
    enum Axis: Int64 { case horizontal = 1, vertical }
    enum Phase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }
    struct Sample {
        let axis: Axis
        let phase: Phase
        let distance: Double
        let velocity: Double

        static func read(_ event: CGEvent) -> Self? {
            func integer(_ index: UInt32) -> Int64 {
                guard let field = CGEventField(rawValue: index) else { return 0 }
                return event.getIntegerValueField(field)
            }
            func number(_ index: UInt32) -> Double {
                guard let field = CGEventField(rawValue: index) else { return 0 }
                return event.getDoubleValueField(field)
            }
            guard integer(110) == 23, let axis = Axis(rawValue: integer(123)),
                  let phase = Phase(rawValue: integer(132)) else { return nil }
            return Self(axis: axis, phase: phase, distance: number(124),
                        velocity: number(axis == .horizontal ? 129 : 130))
        }
    }

    enum Result: Equatable { case pass, consume, send(SpaceAction) }
    private var axis: Axis?
    private var lastTime: TimeInterval = 0
    private var distance: Double = 0
    private var valid = false

    func tracking(at now: TimeInterval) -> Bool {
        axis != nil && now >= lastTime && now - lastTime < 1
    }

    // Latch the initial destination. Once cancelled, drain this gesture
    // without switching either computer. A completed swipe sends one chord.
    mutating func route(_ sample: Sample, now: TimeInterval, eligible: Bool, reverse: Bool) -> Result {
        if sample.phase == .began {
            self = Self()
            guard eligible, sample.distance.isFinite else { return .pass }
            axis = sample.axis
            valid = true
        } else if !tracking(at: now) || sample.axis != axis {
            self = Self()
            return .pass
        }
        lastTime = now
        valid = valid && eligible && sample.distance.isFinite && sample.velocity.isFinite
        if sample.phase == .cancelled {
            self = Self()
            return .consume
        }
        if sample.phase != .ended || sample.distance != 0 { distance = sample.distance }
        guard sample.phase == .ended else { return .consume }
        defer { self = Self() }
        guard valid else { return .consume }
        let direction = abs(distance) >= 0.06 ? distance : sample.velocity
        guard abs(direction) >= 0.06 else { return .consume }
        switch sample.axis {
        case .horizontal: return .send((direction < 0) != reverse ? .next : .previous)
        case .vertical: return .send(direction > 0 ? .overview : .windows)
        }
    }
}

// Only the left, right and middle buttons can start remote drags.
// A driver may keep an extra thumb button held for the entire gesture.
@MainActor struct SpaceSwipeRoute {
    private weak var destination: DesktopView?
    private var swipe = SpaceSwipe()

    func tracking(at now: TimeInterval) -> Bool { swipe.tracking(at: now) }

    mutating func cancel() { destination = nil }

    static func target(in root: DesktopView, at point: CGPoint, buttons: Int) -> DesktopView? {
        guard let window = root.window, root.inputReady, !root.busy, buttons & 7 == 0,
              root.stage?.session?.readout.toolbarBusy != true,
              let view = root.target(at: root.convert(window.convertPoint(fromScreen: point), from: nil)),
              !view.busy, view.dragPoint(at: point) != nil else { return nil }
        return view
    }

    mutating func handle(_ sample: SpaceSwipe.Sample, in root: DesktopView, at point: CGPoint,
                         buttons: Int, now: TimeInterval, reverse: Bool) -> Bool {
        let view = Self.target(in: root, at: point, buttons: buttons)
        // Drain a swipe begun before the new display is visible, even when
        // its final event arrives after the first frame.
        if root.switchingDisplay && sample.phase == .began {
            destination = nil
            _ = swipe.route(sample, now: now, eligible: true, reverse: reverse)
            return true
        }
        if sample.phase == .began { destination = view }
        defer {
            if sample.phase == .ended || sample.phase == .cancelled { destination = nil }
        }
        let eligible = view != nil && view === destination
        switch swipe.route(sample, now: now, eligible: eligible, reverse: reverse) {
        case .pass: return false
        case .consume: return true
        case .send(let action):
            if let view, let position = view.dragPoint(at: point), !view.sendSpace(action, at: position) {
                root.showNotice("Couldn’t send the desktop shortcut.")
            }
            return true
        }
    }
}

@MainActor final class SpaceGestureCapture {
    private weak var stage: StageView?
    private var route = SpaceSwipeRoute()
    private var reverse = false
    private var shortcuts = Set<UInt16>()
    private var source: CFRunLoopSource?
    private final class Tap {
        let port: CFMachPort
        init(_ port: CFMachPort) { self.port = port }
        deinit { CFMachPortInvalidate(port) }
    }
    private var tap: Tap?
    static var enabled: Bool { !UserDefaults.standard.bool(forKey: "localSpaceGestures") }

    func start(_ stage: StageView, keyboardAtHID: Bool) -> Bool {
        stop()
        guard Self.enabled else { return false }
        // macOS 26 used the opposite horizontal sign. The preference also
        // allows for trackpad drivers with a different direction convention.
        let tahoe = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
        reverse = tahoe != UserDefaults.standard.bool(forKey: "reverseSpaceSwipes")
        var mask: CGEventMask = (1 << 30) | (1 << 29)
        // Some mouse utilities send Control-arrow downstream of the HID tap.
        // Physical keys already consumed by that tap cannot reach this one.
        if keyboardAtHID { mask |= (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let consumed = MainActor.assumeIsolated {
                Unmanaged<SpaceGestureCapture>.fromOpaque(context).takeUnretainedValue().receive(type, event)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return false }
        self.stage = stage
        tap = Tap(port)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard CGEvent.tapIsEnabled(tap: port) else { stop(); return false }
        return true
    }

    func cancelSwipe() { route.cancel() }
    func transfer(to stage: StageView) { self.stage = stage }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap.port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        tap = nil
        stage = nil
        route = SpaceSwipeRoute()
        shortcuts.removeAll()
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard let stage, stage.capturesShortcuts else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput || IsSecureEventInputEnabled() {
            stage.stopCapture(.interrupted)
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        let root = stage.desktop
        guard stage.canCapture, let window = root.window else {
            stage.pauseCapture()
            return false
        }
        if type.rawValue == 29 { return route.tracking(at: now) }
        let point = NSEvent.mouseLocation
        func foreground() -> Bool {
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
        }
        if type == .keyDown || type == .keyUp {
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            if type == .keyUp { return shortcuts.remove(code) != nil }
            if shortcuts.contains(code) && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
            let mods = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue)).wireBits
            guard let action = SpaceAction.shortcut(code, modifiers: mods), foreground() else { return false }
            if root.switchingDisplay { shortcuts.insert(code); return true }
            guard let view = SpaceSwipeRoute.target(in: root, at: point, buttons: NSEvent.pressedMouseButtons),
                  let position = view.dragPoint(at: point) else { return false }
            shortcuts.insert(code)
            view.sendSpace(action, at: position)
            return true
        }
        guard type.rawValue == 30, let sample = SpaceSwipe.Sample.read(event) else { return false }
        if sample.phase == .began || sample.phase == .ended {
            guard foreground() else {
                let consumed = route.tracking(at: now)
                route = SpaceSwipeRoute()
                return consumed
            }
        }
        return route.handle(sample, in: root, at: point, buttons: NSEvent.pressedMouseButtons,
                            now: now, reverse: reverse)
    }
}
