import AppKit
import ApplicationServices

struct WindowScreen: Equatable {
    let id: CGDirectDisplayID
    let bounds, usable: CGRect
    let virtual: Bool

    @MainActor static func current() -> [Self] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            let bounds = CGDisplayBounds(id)
            let visible = screen.visibleFrame
            // Accessibility uses a top-left origin, AppKit uses bottom-left.
            let usable = CGRect(x: bounds.minX + visible.minX - screen.frame.minX,
                                y: bounds.minY + screen.frame.maxY - visible.maxY,
                                width: visible.width, height: visible.height)
            let tail = screen.localizedName == "TailRemote Display" ||
                (CGDisplayVendorNumber(id) == 0x5456 && CGDisplayModelNumber(id) == 1 &&
                 CGDisplaySerialNumber(id) == 1)
            return Self(id: id, bounds: bounds, usable: usable, virtual: tail)
        }
    }

    static func owner(of frame: CGRect, screens: [Self]) -> Self? {
        let areas = screens.map { screen -> (Self, CGFloat) in
            let part = frame.intersection(screen.bounds)
            return (screen, part.isNull ? 0 : part.width * part.height)
        }
        return areas.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    // Allow for macOS tiling margins, rounding and notch/menu-bar insets.
    // A full-height half or a deliberately smaller window must stay that size.
    func isMaximized(_ frame: CGRect) -> Bool {
        let margin: CGFloat = 12
        // A window may extend past the visible frame, especially while
        // macOS recalculates the Dock and menu bar on a display change.
        // Measure uncovered space, not the absolute distance to each edge.
        let top = max(usable.minY + margin, bounds.minY + 44)
        return frame.minX <= usable.minX + margin &&
            frame.maxX >= usable.maxX - margin &&
            frame.minY <= top && frame.maxY >= usable.maxY - margin
    }

    // WindowServer can center a window with the original height and
    // clamped width after switching screens. Allow a second size write
    // only for that predictable placement or the requested position.
    static func shouldRetry(_ current: CGRect, original: CGRect, requested: CGRect, filled: Bool) -> Bool {
        if current == original { return true }
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1 }
        if near(current.minX, requested.minX) && near(current.minY, requested.minY) { return true }
        guard filled else { return false }
        func aligned(_ start: CGFloat, _ center: CGFloat, _ edge: CGFloat, _ middle: CGFloat) -> Bool {
            near(start, edge) || near(center, middle)
        }
        return aligned(current.minX, current.midX, requested.minX, requested.midX) &&
            aligned(current.minY, current.midY, requested.minY, requested.midY) &&
            (near(current.width, original.width) || near(current.width, requested.width)) &&
            (near(current.height, original.height) || near(current.height, requested.height))
    }

    func restoredFrame(_ original: CGRect, from source: Self, resizable: Bool) -> CGRect {
        if bounds == source.bounds && usable == source.usable { return original }
        return place(original, from: source, resizable: resizable)
    }

    // Keep edge alignment and normalized position in the available travel.
    func place(_ frame: CGRect, from source: Self, resizable: Bool) -> CGRect {
        func position(_ value: CGFloat, _ old: CGFloat, _ travel: CGFloat,
                      _ new: CGFloat, _ room: CGFloat) -> CGFloat {
            let fraction = travel > 0 ? min(1, max(0, (value - old) / travel)) : 0.5
            return (new + fraction * max(0, room)).rounded()
        }
        if resizable && source.isMaximized(frame) { return usable }
        let w = resizable ? min(frame.width, usable.width) : frame.width
        let h = resizable ? min(frame.height, usable.height) : frame.height
        let origin = source.usable
        return CGRect(x: position(frame.minX, origin.minX, origin.width - frame.width, usable.minX, usable.width - w),
                      y: position(frame.minY, origin.minY, origin.height - frame.height, usable.minY, usable.height - h),
                      width: w, height: h)
    }
}

private struct AppWindow {
    let pid: pid_t
    let app, element: AXUIElement
    let source: WindowScreen
    let original: CGRect
    let resizable: Bool

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private static func readFrame(_ window: AXUIElement) -> CGRect? {
        guard let position = value(window, kAXPositionAttribute), let size = value(window, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    // Incremental observations retain only windows of live apps. Never
    // move a cached window on the strength of a timed-out observation.
    static func observe(_ screens: [WindowScreen], processes: [pid_t], prior: [Self],
                        changed: [pid_t]? = nil) -> (live: [Self], retained: [Self]) {
        var live = [Self](), retained = [Self]()
        let deadline = ContinuousClock.now + .milliseconds(1250)
        for pid in processes {
            if Task.isCancelled || ContinuousClock.now >= deadline || changed?.contains(pid) == false {
                retained += prior.filter { $0.pid == pid }
                continue
            }
            var timedOut = false
            let rows = list(pid: pid, screens: screens, failed: &timedOut, deadline: deadline)
            if timedOut { retained += prior.filter { $0.pid == pid } }
            else { live += rows }
        }
        return (live, retained)
    }

    static func list(pid: pid_t, screens: [WindowScreen]) -> [Self] {
        var failed = false
        return list(pid: pid, screens: screens, failed: &failed, deadline: .now + .seconds(1))
    }

    private static func list(pid: pid_t, screens: [WindowScreen], failed: inout Bool,
                             deadline: ContinuousClock.Instant) -> [Self] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var raw: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard result == .success, let elements = raw as? [AXUIElement] else {
            failed = result == .cannotComplete
            return []
        }
        return elements.compactMap { element in
            guard !failed && ContinuousClock.now < deadline else { failed = true; return nil }
            AXUIElementSetMessagingTimeout(element, 0.15)
            let start = ContinuousClock.now
            defer { if ContinuousClock.now - start >= .milliseconds(145) { failed = true } }
            guard value(element, kAXRoleAttribute) as? String == kAXWindowRole,
                  value(element, "AXFullScreen") as? Bool != true else { return nil }
            var movable = DarwinBoolean(false), sizable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &movable) == .success,
                  movable.boolValue, let frame = readFrame(element), !frame.isEmpty,
                  let source = WindowScreen.owner(of: frame, screens: screens) else { return nil }
            AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &sizable)
            // Some maximized apps report AXSize as read-only until they move.
            // Missing AXSubrole is common for custom app windows.
            let filled = source.isMaximized(frame)
            return Self(pid: pid, app: app, element: element, source: source, original: frame,
                        resizable: sizable.boolValue || filled)
        }
    }

    private func position(_ origin: CGPoint) {
        var point = origin
        if let value = AXValueCreate(.cgPoint, &point) {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
        }
    }

    private func resize(_ size: CGSize) {
        var dimensions = size
        if let value = AXValueCreate(.cgSize, &dimensions) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
        }
    }

    var currentFrame: CGRect? { Self.readFrame(element) }

    func apply(_ frame: CGRect, retry: Bool = false) {
        guard Self.value(element, "AXFullScreen") as? Bool != true,
              let current = Self.readFrame(element), current != frame else { return }
        if retry && !WindowScreen.shouldRetry(current, original: original, requested: frame,
                                               filled: source.isMaximized(original)) { return }

        // Some apps animate AX updates, causing consecutive frame writes to
        // cancel one another. Scope the workaround to this app and operation.
        let enhanced = "AXEnhancedUserInterface"
        let suppress = resizable && current.size != frame.size &&
            Self.value(app, enhanced) as? Bool == true &&
            AXUIElementSetAttributeValue(app, enhanced as CFString, kCFBooleanFalse) == .success
        defer {
            if suppress { AXUIElementSetAttributeValue(app, enhanced as CFString, kCFBooleanTrue) }
        }
        // Shrink before crossing displays, then expand on the destination.
        if resizable && !retry && current.size != frame.size {
            let smaller = CGSize(width: min(frame.width, current.width), height: min(frame.height, current.height))
            if smaller != current.size { resize(smaller) }
        }
        if retry && current.size != frame.size && resizable {
            // Size first once the target display owns the window.
            resize(frame.size)
        }
        if current.origin != frame.origin { position(frame.origin) }
        guard resizable, let actual = Self.readFrame(element) else { return }
        if actual.size != frame.size { resize(frame.size) }
        // AppKit can clamp a position while the old window is still too wide.
        if let final = Self.readFrame(element), final.size == frame.size, final.origin != frame.origin {
            position(frame.origin)
        }
    }
}

// Keep window references in memory only. Never query window titles or content.
actor WindowPlacement {
    private var saved: [AppWindow] = []
    private var target: WindowScreen?

    // macOS automatically reattaches some windows when a known display
    // returns. By the time the host confirms the stream, their physical
    // frames are already gone. Keep only the last stable physical layout.
    private var physical: [AppWindow] = []
    private var sampled: ContinuousClock.Instant?

    func remember(screens: [WindowScreen], processes: [pid_t], changed: [pid_t]? = nil) async {
        guard target == nil, !screens.contains(where: { $0.virtual }),
              sampled.map({ $0.duration(to: .now) >= .seconds(2) }) ?? true else { return }
        let scan = AppWindow.observe(screens, processes: processes, prior: physical, changed: changed)
        guard await WindowScreen.current() == screens, !Task.isCancelled, target == nil else { return }
        physical = scan.live + scan.retained
        sampled = .now
    }

    func forget() {
        physical.removeAll()
        sampled = nil
    }

    private var revision = 0

    private func apply(_ changes: [(AppWindow, CGRect)]) async {
        revision += 1
        let current = revision
        for (window, frame) in changes { window.apply(frame) }
        guard !changes.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        guard revision == current else { return }
        for (window, frame) in changes { window.apply(frame, retry: true) }
    }

    func move(to screen: WindowScreen, screens: [WindowScreen], processes: [pid_t]) async -> Int {
        if target == nil {
            let live = processes.flatMap { AppWindow.list(pid: $0, screens: screens) }
            saved = live.compactMap { window in
                // Prefer live positions unless macOS moved this very window
                // onto the virtual display before our first scan.
                if !window.source.virtual { return window }
                guard window.source.id == screen.id,
                      let prior = physical.first(where: { CFEqual($0.element, window.element) }),
                      screens.contains(where: { $0.id == prior.source.id && !$0.virtual }) else { return nil }
                return prior
            }
            forget()
        }
        if target != screen {
            target = screen
            await apply(saved.map { window in
                (window, screen.place(window.original, from: window.source, resizable: window.resizable))
            })
        }
        return saved.count
    }

    func restore(screens: [WindowScreen]) async {
        let changes: [(AppWindow, CGRect)] = saved.compactMap { window in
            guard let screen = screens.first(where: { $0.id == window.source.id && !$0.virtual }) else { return nil }
            return (window, screen.restoredFrame(window.original, from: window.source, resizable: window.resizable))
        }
        // Preserve the originals across a rapid exit and re-entry.
        if target != nil { physical = saved; sampled = nil }
        target = nil
        saved.removeAll()
        await apply(changes)
    }
}

// The approved viewer can restore the same live AX windows. Never identify a
// window by its title, or persist a process identifier across application runs.
actor WorkspaceWindows {
    private var saved = [AppWindow]()
    private var sampling = false
    private var lastSample: ContinuousClock.Instant?

    // Retain a recent fallback if transport fails before the final snapshot.
    func sample(screens: [WindowScreen], processes: [pid_t], changed: [pid_t]? = nil) async {
        guard sampling, screens.count == 2,
              lastSample.map({ ContinuousClock.now - $0 >= .seconds(4) }) ?? true else { return }
        let stamp = ContinuousClock.now
        lastSample = stamp
        let scan = AppWindow.observe(screens, processes: processes, prior: saved, changed: changed)
        guard await WindowScreen.current() == screens, lastSample == stamp, sampling, !Task.isCancelled else { return }
        saved = scan.live.filter { $0.source.virtual } + scan.retained
    }

    struct Result: Sendable {
        var moved = 0, unchanged = 0, skipped = 0
        var summary: String { "\(moved) moved · \(unchanged) unchanged · \(skipped) skipped" }

        static func matches(_ frame: CGRect?, _ requested: CGRect) -> Bool {
            guard let frame else { return false }
            return abs(frame.minX - requested.minX) <= 2 && abs(frame.minY - requested.minY) <= 2 &&
                abs(frame.width - requested.width) <= 2 && abs(frame.height - requested.height) <= 2
        }
    }

    func perform(_ action: WorkspaceAction, screens: [WindowScreen], processes: [pid_t],
                 valid: @MainActor @Sendable () -> Bool) async -> Result? {
        guard let panel = screens.first(where: { !$0.virtual }),
              let desktop = screens.first(where: { $0.virtual }) else { return nil }
        sampling = false
        lastSample = nil
        if action == .start { saved.removeAll(); return Result() }
        if action == .adopt || (action == .resume && saved.isEmpty) {
            sampling = true
            return Result()
        }
        let scan = AppWindow.observe(screens, processes: processes, prior: saved)
        let live = scan.live
        func current() async -> Bool {
            guard !Task.isCancelled, await valid() else { return false }
            return await WindowScreen.current() == screens
        }
        guard await current() else { return nil }
        var result = Result()
        var changes: [(AppWindow, CGRect)] = []
        if action == .resume {
            for prior in saved {
                guard let window = live.first(where: { CFEqual(prior.element, $0.element) }) else {
                    result.skipped += 1
                    continue
                }
                changes.append((window, desktop.restoredFrame(prior.original, from: prior.source, resizable: window.resizable)))
            }
        } else {
            let returning = live.filter { $0.source.virtual }
            saved = action == .save ? returning + scan.retained : []
            result.skipped += scan.retained.count
            changes = returning.map { ($0, panel.place($0.original, from: $0.source, resizable: $0.resizable)) }
        }
        var pending: [(AppWindow, CGRect)] = []
        for (window, frame) in changes {
            guard await current() else { return nil }
            if Result.matches(window.currentFrame, frame) { result.unchanged += 1; continue }
            window.apply(frame)
            pending.append((window, frame))
        }
        if !pending.isEmpty {
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return nil }
            for (window, frame) in pending {
                guard await current() else { return nil }
                if !Result.matches(window.currentFrame, frame) { window.apply(frame, retry: true) }
                if Result.matches(window.currentFrame, frame) { result.moved += 1 }
                else { result.skipped += 1 }
            }
        }
        sampling = action == .resume
        lastSample = .now
        return result
    }
}
