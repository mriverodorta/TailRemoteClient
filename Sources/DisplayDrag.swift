import TailRoveCore
import AppKit

// TailRemote tracks held buttons per WebRTC session. Only the original
// session may release its press. On a second screen it sends ordinary motion.
// Join these events on the host without synthesizing another click.
struct DisplayDragState {
    private var source: CGRect?
    private var destination: CGPoint?

    mutating func update(_ type: CGEventType, at point: CGPoint, displays: [CGRect]) -> (CGEventType, CGPoint) {
        switch type {
        case .leftMouseDown:
            source = displays.first { $0.contains(point) }
            destination = nil
        case .leftMouseDragged:
            destination = nil
        case .mouseMoved:
            if let source, !source.contains(point), displays.contains(where: { $0.contains(point) }) {
                destination = point
                return (.leftMouseDragged, point)
            }
        case .leftMouseUp:
            defer { self = Self() }
            if let destination { return (.leftMouseUp, destination) }
        default: break
        }
        return (type, point)
    }
}

@MainActor final class DisplayDragHost {
    private var tap: CFMachPort?
    private var expiry: Task<Void, Never>?
    private var pid: pid_t = 0
    private var screens = [CGRect]()
    private var state = DisplayDragState()
    private var session = ""

    func enable(session: String) -> Bool {
        guard AXIsProcessTrusted(),
              let server = NSRunningApplication.runningApplications(withBundleIdentifier: "com.reddawn.tailremote")
                .first(where: { $0.executableURL?.lastPathComponent == "TailRemote" }) else { return false }
        let bounds = WindowScreen.current().map(\.bounds)
        guard bounds.count > 1 else { return false }
        if self.session != session || pid != server.processIdentifier || screens != bounds { stop() }
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { stop() }
        if tap == nil {
            let mask = [CGEventType.leftMouseDown, .leftMouseDragged, .mouseMoved, .leftMouseUp]
                .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, context in
                if let context {
                    MainActor.assumeIsolated {
                        Unmanaged<DisplayDragHost>.fromOpaque(context).takeUnretainedValue().receive(type, event)
                    }
                }
                return Unmanaged.passUnretained(event)
            }
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return false }
            pid = server.processIdentifier
            screens = bounds
            self.session = session
            tap = port
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            guard CGEvent.tapIsEnabled(tap: port) else { stop(); return false }
        }
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.stop()
        }
        return true
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(pid) else { return }
        let (next, location) = state.update(type, at: event.location, displays: screens)
        if next != type {
            event.type = next
            event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        }
        if location != event.location { event.location = location }
    }

    func stop() {
        expiry?.cancel()
        expiry = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        state = DisplayDragState()
        pid = 0
    }
}

extension AudioLease {
    static func dragRequest(_ sessions: [String]) -> Self {
        let key = "drag-v1|" + sessions.sorted().joined(separator: "|")
        var request = Self(sessionID: key, grab: true, probe: true)
        // Older clients only see a layout query which cannot claim audio.
        request.layout = true
        request.drag = true
        return request
    }

    func matchesDrag(_ host: Host) -> Bool {
        guard drag == true, layout == true, probe, grab, origins == nil,
              host.sameDevice == true, let ids = host.sessions?.map(\.id),
              ids.count > 1, Set(ids).count == ids.count else { return false }
        return session == Self.dragRequest(ids).session
    }
}
