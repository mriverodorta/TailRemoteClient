@testable import TailRoveCore
import AppKit
import AVFoundation
import CoreVideo
import SwiftUI
import WebRTC

private final class ReleaseProbe: PlaybackLink, @unchecked Sendable {
    private let lock = NSLock()
    private var sent = [AudioLease]()
    var packets: [AudioLease] { lock.withLock { sent } }
    func send(_ packet: AudioLease, port: UInt16?) { lock.withLock { sent.append(packet) } }
    func confirm(_ request: AudioLease) async -> Bool { false }
    func claim(_ session: String, probe: Bool, grab: Bool, group: Bool) async -> Bool { false }
}

final class TestHost: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private let lock = NSLock()
    private var packets = [Data]()
    private var channel: RTCDataChannel?
    var received: [Data] { lock.withLock { packets } }
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        guard dataChannel.label == "input" else { return }
        lock.withLock { channel = dataChannel }
        dataChannel.delegate = self
    }
    func send(_ data: Data) throws {
        let input = lock.withLock { channel }
        guard input?.sendData(RTCDataBuffer(data: data, isBinary: true)) == true else {
            throw ViewerError("Cannot send test clipboard notification")
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        lock.withLock { packets.append(buffer.data) }
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}

@MainActor private final class TestClipboard {
    let board = NSPasteboard.withUniqueName()
    let large = String(repeating: "ü", count: 40000)
    var uploads = [String]()
    var fail = false
    lazy var sync = makeSync()
    private func makeSync() -> ClipboardSync {
        ClipboardSync(board: board, read: { [unowned self] in
            try await Task.sleep(for: .milliseconds(30))
            return self.large
        }, write: { [unowned self] text in
            try await Task.sleep(for: .milliseconds(40))
            if self.fail { throw ViewerError("Simulated upload failure") }
            self.uploads.append(text)
        })
    }

    func check(viewer: Receiver, server: TestHost) async throws {
        let desktop = DesktopView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        desktop.attach(viewer)
        defer { desktop.detach() }
        func command(_ code: UInt16) {
            desktop.sendKey(.init(code: 55, down: true, mods: 8))
            desktop.sendKey(.init(code: code, down: true, mods: 8))
            desktop.sendKey(.init(code: code, down: false, mods: 8))
            desktop.sendKey(.init(code: 55, down: false, mods: 0))
        }
        func set(_ text: String, type: NSPasteboard.PasteboardType = .string) {
            board.clearContents()
            board.setString(text, forType: type)
        }
        let remote = "Hello 🌎\nhttps://example.org/á"
        let frame = Data([18, 0, UInt8(remote.utf8.count), 0, 0, 0] + Array(remote.utf8))
        set("original")
        sync.allowUpload = false
        sync.allowDownload = false
        sync.expectCopy()
        sync.receive(frame)
        guard sync.localChange == nil, board.string(forType: .string) == "original" else {
            throw ViewerError("Clipboard privacy settings ignored")
        }
        sync.allowUpload = true
        sync.allowDownload = true
        try server.send(frame)
        try await Task.sleep(for: .milliseconds(80))
        guard board.string(forType: .string) == "original" else { throw ViewerError("Unsolicited clipboard write") }
        command(8)
        try server.send(Data([18, 0, 255, 0, 0, 0, 65]))
        try server.send(frame)
        for _ in 0..<100 where board.string(forType: .string) != remote {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard board.string(forType: .string) == remote else { throw ViewerError("Remote Unicode copy failed") }
        command(9)
        try await Task.sleep(for: .milliseconds(100))
        guard uploads.isEmpty else { throw ViewerError("Remote copy echoed back to host") }
        command(8)
        try server.send(Data([18, 1, 0, 0, 0, 0]))
        for _ in 0..<100 where board.string(forType: .string) != large {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard board.string(forType: .string) == large else { throw ViewerError("Large text copy failed") }
        let link = "https://example.org/test?x=1&y=2"
        command(8)
        sync.receive(Data([18, 1, 0, 0, 0, 0]))
        set(link, type: .URL)
        try await Task.sleep(for: .milliseconds(100))
        guard board.string(forType: .URL) == link else { throw ViewerError("Late fetch replaced local copy") }

        let first = server.received.count
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9)!
        desktop.sendCommand(event)
        desktop.sendKey(.init(code: 0, down: true, mods: 0))
        desktop.sendKey(.init(code: 0, down: false, mods: 0))
        let paste = Wire.key("KeyV", down: true, mods: 8)
        let expected = [Wire.key("MetaLeft", down: true, mods: 8), paste,
                        Wire.key("KeyV", down: false, mods: 8), Wire.key("MetaLeft", down: false, mods: 0),
                        Wire.key("KeyA", down: true, mods: 0), Wire.key("KeyA", down: false, mods: 0)]
        for _ in 0..<100 where server.received.count < first + expected.count {
            if uploads.isEmpty && server.received.dropFirst(first).contains(paste) {
                throw ViewerError("Host pasted before the clipboard write finished")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard uploads == [link], Array(server.received.dropFirst(first)) == expected else {
            throw ViewerError("Local link paste or keyboard ordering failed")
        }
        set(remote)
        command(9)
        try await Task.sleep(for: .milliseconds(150))
        guard uploads == [link, remote] else { throw ViewerError("Local text upload failed") }
        let last = server.received.count
        set("protected")
        board.setString("yes", forType: .init("org.nspasteboard.ConcealedType"))
        command(9)
        try await Task.sleep(for: .milliseconds(80))
        set("failure")
        fail = true
        command(9)
        desktop.sendKey(.init(code: 36, down: true, mods: 0))
        desktop.sendKey(.init(code: 36, down: false, mods: 0))
        try await Task.sleep(for: .milliseconds(100))
        fail = false
        set("cancel")
        command(9)
        desktop.releaseInput()
        try await Task.sleep(for: .milliseconds(100))
        guard uploads.count == 2, !server.received.dropFirst(last).contains(paste),
              !server.received.dropFirst(last).contains(Wire.key("Enter", down: true, mods: 0)) else {
            throw ViewerError("Unexpected upload or stale paste after protection, failure or cancellation")
        }
        print("Two-way clipboard, links, Unicode, large text, ordering, privacy and cancellation passed")
    }
}

// Record requests without activating the test runner or displaying a window.
@MainActor private final class FocusWindow: NSWindow {
    var onFront: (() -> Void)?
    override func makeKeyAndOrderFront(_ sender: Any?) { onFront?() }
}

@main struct Loopback {
    @MainActor static func main() async {
        if CommandLine.arguments.contains("--check-visibility") { runApplicationTest(); return }
        await runChecks()
    }

    @MainActor static func runApplicationTest() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            await runChecks()
            exit(0)
        }
        app.run()
    }

    @MainActor static func runChecks() async {
        do {
            try await check()
        } catch {
            print("Test failed", error.localizedDescription)
            exit(1)
        }
    }
    @MainActor static func checkOptionalAudio(_ viewer: Receiver, peer: RTCPeerConnection) async throws {
        let old = Data(#"{"grab":false,"muted":true,"volume":0.02}"#.utf8)
        var preference = try JSONDecoder().decode(AudioPreference.self, from: old)
        guard preference.muted else { throw ViewerError("Unexpected autoplay") }
        preference.toggleSpeaker()
        guard !preference.muted, !preference.grab else { throw ViewerError("Speaker grabbed remote output") }
        preference.setGrab(true)
        guard preference.grab && !preference.muted else { throw ViewerError("Silent handoff") }
        preference.toggleSpeaker()
        guard preference.grab && preference.muted else { throw ViewerError("Mute released the remote") }
        preference.setGrab(false)
        guard !preference.grab && preference.muted else { throw ViewerError("Failed release while muted") }
        preference.setGrab(true)
        preference.setGrab(false)
        let encoded = try JSONEncoder().encode(preference)
        guard preference == AudioPreference(), !String(decoding: encoded, as: UTF8.self).contains("volume")
            else { throw ViewerError("Legacy playback volume survived") }
        var keyboard = CapturedKeyboard()
        for code: UInt16 in [72, 73, 74] {
            guard keyboard.route(.keyDown, code: code, flags: []) == .pass,
                  keyboard.route(.keyUp, code: code, flags: []) == .pass,
                  Keyboard.route(code, flags: [], capture: true) == .standard else {
                throw ViewerError("Captured system volume key")
            }
        }
        let control = Playback()
        control.setGrab(true)
        guard !control.settings.grab else { throw ViewerError("Accepted unverified Grab Audio") }
        let request = AudioLease(sessionID: "sample", grab: true, probe: true)
        var requests = AudioRequests()
        guard requests.action(for: request) == .accept, requests.action(for: request) == .accept else {
            throw ViewerError("Failed checks should be retryable")
        }
        requests.confirm()
        guard requests.action(for: request) == .acknowledge else { throw ViewerError("Lost response could not recover") }
        try await Task.sleep(for: .milliseconds(2))
        let release = AudioLease(sessionID: "sample", grab: false)
        guard requests.action(for: release) == .accept, requests.action(for: request) == .ignore else {
            throw ViewerError("Late packet overrode a release")
        }
        var host = Host(platform: "macos", sessions: [.init(id: "sample")], sameDevice: true,
                        screenRecording: nil, accessibility: nil, displays: [])
        guard request.matches(host), !AudioLease(sessionID: "other", grab: true).matches(host)
            else { throw ViewerError("Session check failed") }
        host = Host(platform: "macos", sessions: [.init(id: "sample"), .init(id: "other")], sameDevice: true,
                    screenRecording: nil, accessibility: nil, displays: [])
        guard !request.matches(host) else { throw ViewerError("Accepted ambiguous speaker session") }
        let probe = ReleaseProbe()
        let grouped = Playback(link: probe)
        grouped.setMultiple(true, sessions: ["other", "sample"])
        grouped.stop()
        grouped.stop()
        guard let packet = probe.packets.first, !packet.grab, !packet.probe, packet.groupAudio == true,
              packet.matchesAudio(host), probe.packets == Array(repeating: packet, count: 3),
              !grouped.multiple, !grouped.ready, grouped.settings == AudioPreference() else {
            throw ViewerError("Disconnect lost the group lease or released it twice")
        }
        print("Multi-display disconnect, group identity and idempotent release passed")
        var drag = AudioLease.dragRequest(["other", "sample"])
        guard drag.matchesDrag(host), !drag.matches(host), !request.matchesDrag(host),
              !AudioLease.dragRequest(["other", "stale"]).matchesDrag(host),
              !AudioLease.dragRequest(["sample"]).matchesDrag(host) else {
            throw ViewerError("Invalid display drag handshake")
        }
        drag.layout = nil
        guard !drag.matchesDrag(host) else { throw ViewerError("Drag accepted without compatible probe") }
        var attempted = false
        do {
            try await viewer.negotiateAudio(true) { sdp in
                attempted = sdp.contains("m=audio ") && sdp.contains("stereo=1")
                throw ViewerError("Simulated server with no audio")
            }
        } catch {
            guard attempted, viewer.ready, !viewer.receivingAudio, viewer.peer.signalingState == .stable
                else { throw ViewerError("Audio rejection affected desktop session") }
            // Exercise an inactive offer with no audio source on the test peer.
            // A server may have processed the earlier offer even if its reply was lost.
            var inactive = false
            try await viewer.negotiateAudio(false) { sdp in
                let section = sdp.components(separatedBy: "m=audio ").last?
                    .components(separatedBy: "\nm=").first
                inactive = sdp.contains("m=audio ") && section?.contains("a=inactive") == true
                try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp))
                let answer = try await peer.answer(for: Receiver.constraints)
                return try await Receiver.localSDP(answer, on: peer)
            }
            guard inactive, !viewer.receivingAudio, viewer.ready, viewer.peer.signalingState == .stable
                else { throw ViewerError("Audio stop did not preserve the session") }
            print("Optional audio, session validation, rollback and inactive audio negotiation passed")
            return
        }
        throw ViewerError("Unexpected audio acceptance")
    }

    @MainActor static func checkTitleBar(fullSize: Bool) throws {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if fullSize { style.insert(.fullSizeContentView) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        guard let button = window.standardWindowButton(.zoomButton) else {
            throw ViewerError("Missing green window button")
        }
        let target = button.target
        let action = button.action
        let originalVisibility = window.titleVisibility
        let originalAspect = window.contentAspectRatio
        let size = CGSize(width: 3456, height: 2234)
        let readout = VideoReadout()
        let toolbar = SessionToolbar(name: "Studio", dimensions: size, kind: .physical,
                                     fullScreen: false, capture: .off, readout: readout, playback: Playback(),
                                     shortcuts: {}, toggle: {}, disconnect: {})
        guard !toolbar.routeHelp.contains("Input paused") else { throw ViewerError("False input warning") }
        for (flag, reason) in [(\VideoReadout.switching, "switching displays"),
                               (\VideoReadout.rendererBlocked, "restoring video"),
                               (\VideoReadout.stalled, "waiting for video")] {
            readout[keyPath: flag] = true
            guard toolbar.routeHelp.contains("Input paused while " + reason) else {
                throw ViewerError("Missing input state in the accessible toolbar label")
            }
            readout[keyPath: flag] = false
        }
        let stage = StageView { fullScreen, capture in
            AnyView(SessionToolbar(name: "Studio", dimensions: size, kind: .physical,
                                   fullScreen: fullScreen, capture: capture,
                                   readout: readout, playback: Playback(), shortcuts: {}, toggle: {}, disconnect: {}))
        }
        stage.desktop.videoSize = size
        for _ in 0..<2 {
            window.contentView = stage
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
            guard window.titleVisibility == .hidden, window.titlebarAccessoryViewControllers.count == 1,
                  let item = window.titlebarAccessoryViewControllers.first, item.layoutAttribute == .left,
                  item.view.frame.width > 510, item.view.frame.width + 90 + 29 <= 800,
                  abs(window.contentLayoutRect.height - window.contentLayoutRect.width * size.height / size.width) <= 1
            else { throw ViewerError("Title bar or windowed video fit failed: \(window.contentLayoutRect)") }
            guard button.target === stage, button.action == #selector(StageView.toggleDisplay) else {
                throw ViewerError("Green button does not use the viewer's full-screen action")
            }
            let regularWidth = item.view.frame.width
            let originalFrame = window.frame
            window.setContentSize(NSSize(width: SessionTitleBar.minimumWidth, height: 362))
            NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
            let narrowWidth = item.view.frame.width
            // Reserve traffic-light space and room for the optional Grab Audio button.
            guard narrowWidth < regularWidth, narrowWidth + 90 + 29 <= SessionTitleBar.minimumWidth else {
                throw ViewerError("Video readings overflowed a narrow title bar (\(narrowWidth) points)")
            }
            window.setFrame(originalFrame, display: false)
            NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
            guard item.view.frame.width == regularWidth else { throw ViewerError("Title bar did not expand \(regularWidth) to \(item.view.frame.width) at \(window.frame.width)") }
            if fullSize {
                var taller = window.frame
                taller.size.height += 45
                let expected = window.contentLayoutRect.height + 45
                window.setFrame(taller, display: false)
                NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
                guard abs(window.contentLayoutRect.height - expected) <= 1,
                      abs(window.contentLayoutRect.width - expected * size.width / size.height) <= 1 else {
                    throw ViewerError("Vertical resize did not preserve the video proportions")
                }
            }
            window.contentView = nil
            guard window.titleVisibility == originalVisibility, window.titlebarAccessoryViewControllers.isEmpty,
                  window.contentAspectRatio == originalAspect else {
                throw ViewerError("Session controls or window constraints survived disconnect")
            }
            guard button.target === target, button.action == action else {
                throw ViewerError("Green button was not restored after disconnect")
            }
        }
        print("Native title bar, windowed video fit, green button and disconnect restoration passed")
    }

    @MainActor static func checkFocusHandoff() throws {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let viewer = FocusWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                                 backing: .buffered, defer: false)
        viewer.isReleasedWhenClosed = false
        defer { viewer.close() }
        let stage = StageView { _, _ in AnyView(EmptyView()) }
        viewer.contentView = stage
        for userExit in [true, false] {
            let child = DisplayWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            child.isReleasedWhenClosed = false
            viewer.addChildWindow(child, ordered: .above)
            stage.desktop.removeFromSuperview()
            child.contentView?.addSubview(stage.desktop)
            var events = [String]()
            var ready = false
            viewer.onFront = {
                events.append("focus")
                ready = child.parent == nil && stage.desktop.window === viewer && viewer.firstResponder === stage.desktop
            }
            let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: child, queue: nil) { _ in
                MainActor.assumeIsolated { events.append("close") }
            }
            stage.returnDesktop(from: child, restoringFocus: userExit)
            NotificationCenter.default.removeObserver(token)
            viewer.onFront = nil
            guard stage.desktop.superview === stage, stage.desktop.frame == stage.bounds,
                  ready == userExit,
                  events == (userExit ? ["focus", "close"] : ["close"]) else {
                throw ViewerError("Full-screen focus handoff failed: \(events), ready: \(ready)")
            }
        }
        print("Viewer focus and keyboard handoff before close, and passive teardown passed")
    }

    @MainActor static func checkOverlay(_ canvas: DesktopView, video: NSView) async throws {
        let original = video.frame
        guard SessionToolbar.Route.lan.rawValue == "LAN", SessionToolbar.Route.tailscale.rawValue == "Tail",
              SessionToolbar.Route.tailscale.description == "Tailscale" else {
            throw ViewerError("Incorrect connection label")
        }
        let readout = VideoReadout()
        func toolbar(_ kind: DisplayKind, _ name: String, _ capture: CaptureMode.State) -> AnyView {
            AnyView(SessionToolbar(name: name, dimensions: CGSize(width: 3456, height: 2234),
                                   kind: kind, fullScreen: true, capture: capture,
                                   route: kind == .physical ? .lan : .tailscale,
                                   readout: readout, playback: Playback(), shortcuts: {}, toggle: {}, disconnect: {}))
        }
        readout.color = .hdr10
        readout.value.mediaRoute = "LAN"
        for (size, limit) in [(ControlSize.mini, 640), (.small, 740), (.regular, 890)] {
            let wide = toolbar(.physical, String(repeating: "Wide", count: 20), .active)
            let host = NSHostingView(rootView: wide.controlSize(size))
            guard host.fittingSize.width + 33 <= CGFloat(limit) else {
                throw ViewerError("Full-screen performance readings overflowed at \(limit) points: \(host.fittingSize.width)")
            }
        }
        let bar = NSHostingView(rootView: toolbar(.physical, "Studio", .off))
        bar.sizingOptions = [.intrinsicContentSize]
        let surface = OverlaySurface(frame: canvas.frame, bar: bar)
        surface.resize(to: canvas.frame.size, menuHeight: 33)
        surface.addSubview(canvas, positioned: .below, relativeTo: surface.barRegion)
        defer { canvas.removeFromSuperview() }
        let edge = NSPoint(x: surface.bounds.midX, y: surface.bounds.maxY)
        let row = NSPoint(x: surface.bounds.midX, y: edge.y - 55)
        guard bar.isHidden else { throw ViewerError("Controls initially visible") }
        surface.trackPointer(at: row, dragging: false)
        surface.trackPointer(at: edge, dragging: true)
        guard bar.isHidden, !surface.revealed else { throw ViewerError("Unexpected toolbar during drag") }
        surface.trackPointer(at: edge, dragging: false)
        guard surface.revealed, !bar.isHidden, !surface.barRegion.isHidden,
              surface.barRegion.frame.width >= min(surface.bounds.width, bar.fittingSize.width) else {
            throw ViewerError("Top edge did not reveal controls immediately")
        }
        surface.trackPointer(at: row, dragging: false)
        try await Task.sleep(for: .milliseconds(350))
        // SwiftUI installs its button hit regions only inside a window.
        let window = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        let menu = NSPoint(x: surface.bounds.midX, y: edge.y - 16)
        let outside = NSPoint(x: 15, y: row.y)
        let corner = NSPoint(x: surface.barRegion.frame.minX + 9, y: surface.barRegion.frame.minY + 9)
        guard surface.revealed, bar.frame == surface.barRegion.bounds,
              abs(surface.barRegion.frame.midX - surface.bounds.midX) <= 0.5,
              (650...835).contains(bar.frame.width),
              surface.hitTest(outside) === canvas, surface.hitTest(corner) === canvas,
              surface.barRegion.frame.maxY == surface.bounds.maxY - 33,
              surface.hitTest(menu) === canvas, surface.hitTest(row)?.isDescendant(of: surface.barRegion) == true,
              canvas.frame == surface.bounds, video.frame == original else {
            throw ViewerError("Overlay changed desktop layout")
        }
        surface.centerToolbar()
        let originalBar = surface.barRegion.frame
        for width in [CGFloat.zero, .nan, .infinity, -1] {
            surface.centerToolbar(measurement: width)
            guard surface.barRegion.frame == originalBar, bar.frame == surface.barRegion.bounds else {
                throw ViewerError("Transient toolbar measurement clipped the controls")
            }
        }
        for x in [originalBar.minX + 26, originalBar.maxX - 26] {
            let point = NSPoint(x: x, y: originalBar.midY)
            guard surface.covers(point), surface.hitTest(point)?.isDescendant(of: bar) == true else {
                throw ViewerError("Floating toolbar lost a side button")
            }
        }
        readout.color = .sdr
        readout.value = VideoPerformance(decodeMS: 12.4, fps: 120, rttMS: 123, mbps: 123.4)
        try await Task.sleep(for: .milliseconds(50))
        surface.centerToolbar()
        guard surface.barRegion.frame == originalBar else { throw ViewerError("Metrics moved toolbar controls: \(originalBar) to \(surface.barRegion.frame)") }
        // From the trailing edge, skip the padding, disconnect and full-screen buttons.
        let keyboard = NSPoint(x: surface.barRegion.frame.maxX - SessionToolbar.inset - 6 - 2 * 33 - 15,
                               y: surface.barRegion.frame.midY)
        surface.pointerDown(at: keyboard)
        guard surface.revealed, surface.hitTest(keyboard)?.isDescendant(of: bar) == true else {
            throw ViewerError("Keyboard button click missed the hosted toolbar")
        }
        bar.rootView = toolbar(.virtual, String(repeating: "Wide", count: 20), .active)
        surface.centerToolbar()
        guard (650...835).contains(bar.frame.width), bar.fittingSize.height == OverlaySurface.barHeight,
              abs(surface.barRegion.frame.midX - surface.bounds.midX) <= 0.5 else {
            throw ViewerError("Toolbar failed to fit long computer names: \(bar.fittingSize)")
        }
        surface.pointerDown(at: row)
        guard surface.revealed else { throw ViewerError("Toolbar click lost") }
        surface.pointerDown(at: menu)
        guard bar.isHidden, surface.hitTest(row) === canvas else { throw ViewerError("Remote menu obstructed") }
        surface.trackPointer(at: edge, dragging: false)
        guard surface.revealed else { throw ViewerError("Controls did not return after menu click") }
        surface.setPinned(true)
        surface.trackPointer(at: .zero, dragging: false)
        surface.pointerDown(at: menu)
        guard surface.revealed, canvas.frame == surface.bounds, video.frame == original else {
            throw ViewerError("Pinned toolbar hid or displaced video")
        }
        surface.setPinned(false)
        surface.trackPointer(at: .zero, dragging: false)
        try await Task.sleep(for: .milliseconds(350))
        guard bar.isHidden, video.frame == original else { throw ViewerError("Controls did not retract") }
        print("Centered glass toolbar, corner and side clicks, instant full-screen controls, drag suppression, hover, retraction and fixed video geometry passed")
    }

    @MainActor static func checkResume(_ window: DisplayWindow, desktop: DesktopView) async throws {
        desktop.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        desktop.videoSize = CGSize(width: 1600, height: 900)
        desktop.layout()
        func click(_ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 400, y: y),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let center = click(300)
        guard let stage = window.stage else { throw ViewerError("Missing capture stage") }
        let mode = stage.capture
        var starts = 0
        func simulateClick(ready: @escaping () -> Bool) {
            mode.resume(while: { true }, focus: {}, when: ready) { starts += 1; mode.started() }
        }
        guard window.contentView?.trackingAreas.contains(where: {
            $0.options.contains([.activeAlways, .mouseEnteredAndExited, .inVisibleRect])
        }) == true else { throw ViewerError("Viewer cannot detect re-entry while inactive") }
        var focusRequests = 0
        var overViewer = true
        var focused = false
        func simulateEntry() {
            mode.resume(while: { overViewer }, focus: { focusRequests += 1 }, when: { focused }) {
                starts += 1
                mode.started()
            }
        }
        window.restorePresentation()
        simulateEntry()
        simulateClick { true }
        guard focusRequests == 0, starts == 0, !desktop.acceptsFirstMouse(for: center) else {
            throw ViewerError("Pointer armed capture without a manual start")
        }
        // Simulate a successful start without installing a system keyboard filter.
        mode.started()
        window.restorePresentation()
        window.restorePresentation()
        window.updatePresentation()
        desktop.mouseMoved(with: center)
        guard mode.state == .paused, desktop.acceptsFirstMouse(for: center),
              !desktop.acceptsFirstMouse(for: click(10)) else {
            throw ViewerError("Incorrect capture state or first-click region after focus loss")
        }
        overViewer = false
        simulateEntry()
        guard focusRequests == 0 else { throw ViewerError("Ineligible entry requested focus") }
        overViewer = true
        simulateEntry()
        guard focusRequests == 1, starts == 0 else { throw ViewerError("Incorrect entry before focus") }
        overViewer = false
        focused = true
        try await Task.sleep(for: .milliseconds(80))
        guard starts == 0 else { throw ViewerError("Pointer left before activation but capture resumed") }
        focused = false
        overViewer = true
        simulateEntry()
        focused = true
        try await Task.sleep(for: .milliseconds(100))
        simulateEntry()
        simulateClick { true }
        guard focusRequests == 2, starts == 1, stage.capturesShortcuts else {
            throw ViewerError("Pointer re-entry failed or captured twice")
        }
        stage.pauseCapture()
        simulateEntry()
        guard starts == 2, stage.capturesShortcuts else { throw ViewerError("Second resume failed") }
        stage.pauseCapture()
        focused = false
        simulateClick { focused }
        window.restorePresentation()
        focused = true
        try await Task.sleep(for: .milliseconds(80))
        guard starts == 2, mode.state == .paused else { throw ViewerError("Stale click survived focus loss") }
        focused = false
        simulateEntry()
        stage.toggleShortcuts()
        focused = true
        simulateEntry()
        simulateClick { true }
        try await Task.sleep(for: .milliseconds(80))
        guard focusRequests == 4, starts == 2, mode.state == .off, !desktop.acceptsFirstMouse(for: center) else {
            throw ViewerError("Manual release did not cancel automatic resume")
        }
        stage.capture.started()
        stage.pauseCapture()
        simulateClick { true }
        guard starts == 3, stage.capturesShortcuts else { throw ViewerError("Click fallback failed") }
        stage.toggleShortcuts()
        simulateEntry()
        guard mode.state == .off, starts == 3 else {
            throw ViewerError("Toggling active capture did not disable automatic resume")
        }
        print("Opt-in, pointer re-entry, delayed focus, rapid exit, manual release and click fallback passed")
    }

    @MainActor static func checkCapture(viewer: Receiver, server: TestHost) async throws {
        // Feed only this test's AppKit objects. Nothing enters the system event queue.
        let stage = StageView { _, _ in AnyView(EmptyView()) }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = DisplayWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.stage = stage
        let surface = OverlaySurface(frame: frame, bar: NSView())
        window.contentView = surface
        let desktop = stage.desktop
        surface.addSubview(desktop)
        desktop.attach(viewer)
        defer { desktop.detach(); window.close() }
        try await checkResume(window, desktop: desktop)

        func event(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                             isARepeat: false, keyCode: code)!
        }
        guard Keyboard.route(5, flags: [.option, .control], capture: false) == .standard,
              Keyboard.route(5, flags: [.option, .control], capture: true) == .remote,
              Keyboard.route(5, flags: [.option, .control, .shift], capture: false) == .toggle,
              Keyboard.route(5, flags: [.option, .control, .shift, .capsLock], capture: true) == .toggle,
              Keyboard.route(5, flags: [.option, .control, .shift, .command], capture: false) == .standard,
              Keyboard.route(3, flags: [.command, .control], capture: false) == .exit,
              Keyboard.route(3, flags: [.command, .control], capture: true) == .remote,
              Keyboard.route(48, flags: .command, capture: false) == .standard,
              Keyboard.route(48, flags: .command, capture: true) == .remote,
              Keyboard.route(12, flags: .command, capture: true) == .remote,
              Keyboard.route(13, flags: .command, capture: true) == .remote,
              !stage.capturesShortcuts else { throw ViewerError("Unexpected shortcut routing") }
        let start = server.received.count
        let letter = [Wire.key("KeyA", down: true, mods: 0), Wire.key("KeyA", down: false, mods: 0)]
        func typeLetter() {
            desktop.keyDown(with: event(.keyDown, 0, []))
            desktop.keyUp(with: event(.keyUp, 0, []))
        }
        // This offscreen window must never install a real event tap.
        typeLetter()
        stage.toggleShortcuts()
        guard !stage.capturesShortcuts else { throw ViewerError("Unfocused capture started") }
        var keyboard = CapturedKeyboard()
        func send(_ type: CGEventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
            guard case let .send(strokes) = keyboard.route(type, code: code, flags: flags)
            else { throw ViewerError("Unexpected shortcut passthrough") }
            for stroke in strokes { desktop.sendKey(stroke) }
        }
        try send(.flagsChanged, 55, .command)
        try send(.keyDown, 48, .command)
        try send(.keyUp, 48, .command)
        try send(.keyDown, 48, [.command, .shift])
        try send(.keyUp, 48, [.command, .shift])
        try send(.flagsChanged, 55, [])
        var expected = letter
        expected += [Wire.key("MetaLeft", down: true, mods: 8),
                     Wire.key("Tab", down: true, mods: 8), Wire.key("Tab", down: false, mods: 8),
                     Wire.key("Tab", down: true, mods: 9), Wire.key("Tab", down: false, mods: 9),
                     Wire.key("MetaLeft", down: false, mods: 0)]
        try send(.keyDown, 90, [])
        try send(.keyDown, 0, [])
        try send(.keyUp, 0, [])
        try send(.keyUp, 90, [])
        expected += [Wire.key("ControlLeft", down: true, mods: 2), Wire.key("AltLeft", down: true, mods: 6),
                     Wire.key("ShiftLeft", down: true, mods: 7), Wire.key("MetaLeft", down: true, mods: 15),
                     Wire.key("KeyA", down: true, mods: 15), Wire.key("KeyA", down: false, mods: 15),
                     Wire.key("MetaLeft", down: false, mods: 7), Wire.key("ShiftLeft", down: false, mods: 6),
                     Wire.key("AltLeft", down: false, mods: 2), Wire.key("ControlLeft", down: false, mods: 0)]
        guard keyboard.route(.keyDown, code: 5, flags: [.control, .option, .shift]) == .release,
              keyboard.route(.keyDown, code: 53, flags: [.command, .option]) == .pass,
              keyboard.route(.keyUp, code: 5, flags: []) == .pass else {
            throw ViewerError("Local release or emergency shortcut intercepted")
        }
        try send(.flagsChanged, 54, .command)
        window.restorePresentation()
        expected += [Wire.key("MetaRight", down: true, mods: 8), Wire.key("MetaRight", down: false, mods: 0)]
        typeLetter()
        expected += letter
        for _ in 0..<100 {
            if server.received.count >= start + expected.count { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard Array(server.received.dropFirst(start)) == expected else {
            throw ViewerError("Unexpected input during app switching, release or resume")
        }
        for modifier: UInt16 in [59, 62, 54, 55, 60, 56, 58, 61] {
            for hyperFirst in [true, false] {
                var test = CapturedKeyboard()
                var held = Set<UInt16>()
                func transition(_ type: CGEventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
                    guard case let .send(strokes) = test.route(type, code: code, flags: flags) else {
                        throw ViewerError("Modifier passed through during Hyper")
                    }
                    for s in strokes {
                        if s.down { held.insert(s.code) } else { held.remove(s.code) }
                    }
                }
                let flag = Keyboard.modifiers[modifier]!
                if hyperFirst { try transition(.keyDown, 90, []) }
                try transition(.flagsChanged, modifier, flag)
                if !hyperFirst { try transition(.keyDown, 90, flag) }
                if hyperFirst { try transition(.keyUp, 90, flag) }
                try transition(.flagsChanged, modifier, [])
                if !hyperFirst { try transition(.keyUp, 90, []) }
                guard held.isEmpty else { throw ViewerError("Hyper left a modifier down") }
            }
        }
        print("Held Command, forward/reverse Tab, Hyper, focus loss, release and normal typing passed")
    }

    @MainActor static func checkReview() async throws {
        let suite = "test.review." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let host = try Endpoint("studio.example.ts.net")
        let id = host.url.absoluteString
        var defaults = ViewerOptions()
        let old = defaults
        ViewerOptions.savePlayback(.smooth, for: id, store: store)
        defaults.clipboardToRemote = false
        defaults.clipboardFromRemote = false
        defaults.policy = .tail
        defaults.save(store: store)
        var value = ViewerOptions.read(id, store: store)
        guard value.policy == .tail, !value.clipboardToRemote, !value.clipboardFromRemote,
              value.mode == .smooth, ViewerOptions.customizations(id, store: store) == ["Playback"] else {
            throw ViewerError("Playback shadowed global privacy choices")
        }
        value.clipboardToRemote = true
        value.save(id, store: store)
        var draft = old
        draft.codec = .h264
        draft.save(id, since: old, store: store)
        ViewerOptions.savePlayback(.interactive, for: id, store: store)
        let merged = ViewerOptions.read(id, store: store)
        guard merged.clipboardToRemote, !merged.clipboardFromRemote, merged.policy == .tail,
              merged.codec == .h264, merged.mode == .interactive else { throw ViewerError("Stale save overwrote settings") }
        store.set(try JSONEncoder().encode(old), forKey: ViewerOptions.key(id))
        guard ViewerOptions.read(id, store: store) == old else { throw ViewerError("Legacy options lost") }

        let computer = Computer(id: 8, name: "Studio", address: id)
        let alias = Computer(id: 9, name: "Office", address: id)
        var changed = alias
        changed.name = "Updated"
        guard (try? ComputerLibrary.validate(alias, in: [changed])) == nil else { throw ViewerError("Stale edit accepted") }
        store.set(Data([1]), forKey: WakeTarget.key(id))
        store.set(Data([1]), forKey: AudioPreference.key(id))
        let list = try ComputerLibrary.removing(alias, from: [computer, alias], clear: true, store: store)
        guard list == [computer], try ComputerLibrary.reserveID(list, store: store) == 10,
              store.data(forKey: WakeTarget.key(id)) != nil else { throw ViewerError("Shared settings lost or ID reused") }
        _ = try ComputerLibrary.removing(computer, from: list, clear: false, store: store)
        guard store.data(forKey: AudioPreference.key(id)) != nil,
              store.data(forKey: WakeTarget.key(id)) != nil else { throw ViewerError("Default removal lost preferences") }
        _ = try ComputerLibrary.removing(computer, from: list, clear: true, store: store)
        guard [WakeTarget.key(id), AudioPreference.key(id), ViewerOptions.key(id)].allSatisfy({
            store.object(forKey: $0) == nil
        }) else { throw ViewerError("Endpoint preferences retained") }

        let subnet = LocalSubnet(interface: "en0", address: 0x0a000001, mask: 0xffffff00)
        let lan = LANAddress("10.0.0.2", port: 7444, networks: [subnet])!
        let local = Computer(id: 10, name: "LAN", address: "", lanAddress: lan.url.absoluteString)
        let sample = Host(direct: .init(enabled: true, listening: true, port: lan.port,
                                        addresses: [.init(address: lan.ip)]),
                          url: id, platform: "macos", sessions: [.init(id: "live")], sameDevice: false,
                          screenRecording: true, accessibility: true, displays: [])
        let registry = ViewerSessions(), first = Session(), second = Session()
        registry.add(first)
        registry.add(second)
        first.connect(computer.destination())
        defer { first.disconnect() }
        try first.reserve(sample, networks: [subnet], registry: registry)
        guard registry.busy(local.destination(networks: [subnet]).id, except: second),
              (try? second.reserve(sample, networks: [subnet], registry: registry)) == nil else {
            throw ViewerError("Concurrent LAN alias accepted")
        }
        first.disconnect()
        guard !registry.busy(lan.url.absoluteString, except: second) else { throw ViewerError("Alias reservation leaked") }

        second.connect(local.destination(networks: [subnet]))
        try second.reserve(sample, networks: [subnet], registry: registry)
        guard registry.busy(id, except: first) else { throw ViewerError("Tailscale alias not reserved") }
        second.disconnect()
        var health = StreamHealth()
        guard !health.check(sample, session: "live"), !health.check(nil, session: "live"),
              !health.check(sample, session: "live"), !health.check(sample, session: "gone"),
              !health.check(nil, session: "gone"), health.check(sample, session: "gone") else { throw ViewerError("Incorrect idle or frozen session detection") }

        var moving = sample
        moving.sessions?[0].framesEncoded = 100
        var idleHealth = StreamHealth()
        guard !idleHealth.check(moving, session: "live"), !idleHealth.check(moving, session: "live") else {
            throw ViewerError("Idle desktop treated as stalled")
        }
        moving.sessions?[0].framesEncoded = 160
        guard idleHealth.check(moving, session: "live") else { throw ViewerError("Missed silent video loss") }
        var burst = FramePacing()
        for n in 0..<20 {
            let now = Double(n) / 1000
            guard burst.schedule(source: Double(n) / 60, now: now, mode: .interactive, jitter: 0.04) == now else {
                throw ViewerError("Interactive mode accumulated latency")
            }
        }
        for fps in [30.0, 60.0] {
            var timing = FramePacing()
            var last = timing.schedule(source: 0, now: 0, mode: .smooth, jitter: 0.04)
            for n in 1...60 {
                let now = Double(n) / fps
                let due = timing.schedule(source: now, now: now, mode: .interactive, jitter: 0.04)
                guard due - last >= 0.799 / fps, due >= now else { throw ViewerError("Playback burst") }
                last = due
            }
            guard abs(last - 60 / fps) < 0.001 else { throw ViewerError("Buffer never drained") }
        }
        var intervals = FrameIntervals()
        for n in 0..<100 { intervals.record(Double(n) / 50) }
        intervals.record(2.1)
        guard let gaps = intervals.take(), abs(gaps.0 - 20) < 0.01, abs(gaps.1 - 120) < 0.01,
              intervals.take() == nil else { throw ViewerError("Bad decoded frame spacing") }
        var progress = AudioRelease(outputRestored: true)
        guard progress.summary.contains("Stopping stream") else { throw ViewerError("Early release confirmation") }
        progress.streamStopped = false
        guard progress.summary.contains("Stream unconfirmed") else { throw ViewerError("Release error hidden") }

        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        let checks = DiscoveryChecks(watchNetwork: false)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                for key in Array(repeating: ["status", "direct"], count: 5).flatMap({ $0 }) + ["status", "direct", "tail"] {
                    group.addTask {
                        _ = await checks.value(key) {
                            await counter.increment()
                            return .service(.confirmed)
                        }
                    }
                }
            }
        }
        guard await counter.count == 3 else { throw ViewerError("Duplicate discovery requests") }
        await checks.invalidate()
        _ = await checks.value("tail") { await counter.increment(); return .service(.confirmed) }
        guard await counter.count == 4 else { throw ViewerError("Stale discovery cache") }
        print("Playback inheritance, legacy snapshots, stale edits, cleanup, verified aliases, idle health, 30/60 FPS, release and discovery (26 to 3) passed")
    }

    @MainActor static func checkLibrary() throws {
        let suite = "test.viewer." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let a = Computer(id: 1, name: "A", address: "a.example.ts.net")
        let b = Computer(id: 2, name: "B", address: "b.example.ts.net")
        let bad = try JSONEncoder().encode([a, a])
        guard Computer.library(bad) == nil, Computer.library(Data([1])) == nil else { throw ViewerError("Invalid library accepted") }
        var options = ViewerOptions()
        options.policy = .tail
        options.save(store: store)
        options.mode = .smooth
        options.save(a.address, store: store)
        guard ViewerOptions.read(a.address, store: store).mode == .smooth,
              ViewerOptions.read(b.address, store: store).mode == .balanced,
              ViewerOptions.read(b.address, store: store).policy == .tail else { throw ViewerError("Settings leaked") }
        var order = LibraryOrder()
        for i in 1...7 { order.visit(i) }
        order.visit(2)
        order.visit(2)
        guard order.recent == [2,7,6,5,4], order.sorted([a,b]) == [b,a] else { throw ViewerError("Incorrect recent order") }
        order.favorites.insert(1)
        guard order.sorted([b,a]) == [a,b] else { throw ViewerError("Favorite order failed") }
        order.remove(1)
        let sessions = ViewerSessions()
        let first = Session(), second = Session()
        sessions.add(first)
        sessions.add(second)
        let token = sessions.prepare(a)
        first.connect(a.destination())
        defer { first.disconnect() }
        guard sessions.take(token) == a, sessions.take(token) == nil,
              sessions.busy(a.destination().id, except: second), !sessions.busy(b.destination().id, except: second),
              !sessions.busy(a.destination().id, except: first) else { throw ViewerError("Window isolation failed") }
        let subnet = LocalSubnet(interface: "en0", address: 0x0a000001, mask: 0xffffff00)
        let lan = LANAddress("10.0.0.2", port: 7444, networks: [subnet])!
        let pair = LANPair(address: lan, tail: nil, networkID: "synthetic")
        guard let wake = WakeTarget.make(hardware: "02:01:02:03:04:05", pair: pair),
              wake.packet == Data([UInt8](repeating: 255, count: 6) + Array(repeating: [2,1,2,3,4,5] as [UInt8], count: 16).flatMap { $0 }),
              WakeTarget.make(hardware: "ff:ff:ff:ff:ff:ff", pair: pair) == nil,
              Set(ShortcutChoice.allCases.map(\.code)).count == ShortcutChoice.allCases.count
        else { throw ViewerError("Wake packet or shortcut mapping failed") }
        print("Preferences, favorites, recent order, window isolation, wake packet and shortcuts passed")
    }

    @MainActor static func checkServerCompatibility() async throws {
        let decoder = JSONDecoder()
        func host(_ fields: String, version: String) throws -> Host {
            let json = """
            {"platform":"macos","codecs":["H265","H264"],"update":{"current":"\(version)"},
             "displays":[{"id":"panel","primary":true\(fields)}]}
            """
            return try decoder.decode(Host.self, from: Data(json.utf8))
        }
        let legacy = try host("", version: "2.4.0")
        let current = try host(#","hdr":true"#, version: "2.5.0")
        let unlisted = try host("", version: "9.0.0")
        let backport = try host(#","hdr":true"#, version: "2.4.0")
        let sdr = try host(#","hdr":false"#, version: "2.5.0")
        func policy(_ host: Host, _ screen: CGFloat = 2, _ options: ViewerOptions = .init()) -> StreamPolicy {
            StreamPolicy(display: host.displays.first, hevc: true, options: options, headroom: screen)
        }
        let unknown = try decoder.decode(Host.self, from: Data(#"{"update":false,"displays":[]}"#.utf8))
        guard unknown.update?.current == nil else { throw ViewerError("Malformed host metadata changed capabilities") }
        let old = policy(legacy)
        let auto = policy(current)
        guard current.update?.current == "2.5.0", auto.hdr, auto.automatic,
              !old.hdr, !old.automatic, policy(backport).hdr, !policy(unlisted).hdr,
              !policy(sdr).hdr, !policy(current, 1).hdr, !policy(current, 2, .init(codec: .h264)).hevc,
              !policy(current, 2, .init(allowHDR: false)).hdr else {
            throw ViewerError("HDR capability or legacy fallback failed")
        }
        func payload(_ policy: StreamPolicy) throws -> [String: Any] {
            let data = try JSONEncoder().encode(policy.offer("sdp", display: "panel", client: "test", limit: 2304))
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        let original = try payload(old), native = try payload(auto)
        guard original["hdr"] == nil, original["preferredCodec"] == nil, original["codec"] as? String == "H265",
              native["hdr"] as? Bool == true, native["preferredCodec"] as? String == "H265",
              native["codec"] as? String == "auto", native["maxWidth"] as? Int == 2304 else {
            throw ViewerError("Unexpected legacy or HDR wire offer")
        }
        if HEVCDecoder.available {
            for hdr in [false, true] {
                let client = try Receiver(hevc: true, hdr: hdr)
                defer { client.close() }
                let sdp = try await client.offer()
                guard sdp.contains("profile-id=1;"), sdp.contains("profile-id=2;") == hdr else {
                    throw ViewerError("Wrong HEVC profile in WebRTC offer")
                }
            }
        }
        var image: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs, &image) == kCVReturnSuccess,
              let image else { throw ViewerError("Could not allocate Main10 test image") }
        let buffer = HDRSurface(image)
        guard StreamColor.detect(buffer) == .sdr else { throw ViewerError("Bit depth alone reported HDR") }
        CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        guard StreamColor.detect(buffer) == .hdr10, StreamColor.surface(buffer) === image,
              buffer.toI420().width == 64 else { throw ViewerError("HDR surface or SDR conversion failed") }
        let sync = "m=video 9 UDP/TLS/RTP/SAVPF 35\r\na=msid:desktop screen\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=msid:desktop system-audio\r\n"
        guard Receiver.sharedMediaStream(sync),
              !Receiver.sharedMediaStream(sync.replacingOccurrences(of: "desktop system", with: "other system")),
              !Receiver.sharedMediaStream(sync.replacingOccurrences(of: "audio 9", with: "audio 0")),
              !Receiver.sharedMediaStream(sync.replacingOccurrences(of: "desktop", with: "-")) else {
            throw ViewerError("WebRTC shared audio and video identification failed")
        }
        let meter = RenderMeter()
        meter.configure(mode: .smooth, jitter: 0.03)
        for frame in 0..<180 {
            if frame == 30 { meter.setSynchronizedAudio(true) }
            if frame == 120 { meter.setSynchronizedAudio(false) }
            let t = Double(frame) / 60
            let delay = meter.schedule(source: t, now: t) - t
            if frame == 119 && delay > 0.001 || frame == 179 && delay < 0.03 {
                throw ViewerError("Video queue did not yield to WebRTC and resume")
            }
        }
        for (data, expected) in [(#"{"maxSizeApplied":true}"#, true), ("{}", false),
                                 (#"{"maxSizeApplied":false}"#, false), ("invalid", false)] {
            guard CaptureLimit.acknowledged(Data(data.utf8)) == expected else {
                throw ViewerError("Live stream update acknowledgement mismatch")
            }
        }
        for limit in [nil, 1600] as [Int?] {
            let data = try JSONEncoder().encode(CaptureLimit(limit))
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["maxWidth"] as? Int == (limit ?? 0), object["maxHeight"] as? Int == (limit ?? 0),
                  object["updateMaxSize"] as? Bool == true else { throw ViewerError("Wrong stream limit request") }
        }
        print("Server capability negotiation, legacy offers, HDR10 surfaces, native sync and live resizing passed")
    }

    @MainActor static func checkVideoOptions() throws {
        // Synthetic candidate addresses and malformed bitstreams only.
        let overlay = "a=candidate:1 1 UDP 1 fd7a:115c:a1e0::1 1234 typ host"
        let other = "a=candidate:2 1 UDP 2 192.0.2.1 1234 typ host"
        let filtered = try MediaPath.tailOnly("v=0\r\n" + overlay + "\r\n" + other)
        guard filtered.contains(overlay), !filtered.contains(other), (try? MediaPath.tailOnly(other)) == nil else {
            throw ViewerError("Tailscale media restriction failed")
        }
        let bytes: [UInt8] = [0,0,1,64,1,5,0,0,0,1,66,1,7,0,0,1,68,1,8,0,0,1,38,1,9]
        guard let frame = HEVCAccessUnit(Data(bytes)), frame.randomAccess, frame.configuration.count == 3,
              frame.picture == Data([0,0,0,3,38,1,9]), HEVCAccessUnit(Data([0,0,1,0,0])) == nil else {
            throw ViewerError("HEVC configuration parsing failed")
        }
        var timing = FramePacing()
        guard timing.schedule(source: 0, now: 1, mode: .interactive, jitter: 0.3) == 1 else {
            throw ViewerError("Interactive mode buffered a frame")
        }
        let smooth = timing.schedule(source: 1, now: 2, mode: .smooth, jitter: 0.1)
        let next = timing.schedule(source: 1.017, now: 2.003, mode: .smooth, jitter: 0.1)
        guard abs(smooth - 2.1) < 0.001, abs(next - smooth - 0.017) < 0.002 else {
            throw ViewerError("Playback timing failed")
        }
        let readout = VideoReadout()
        for i in 0..<75 { readout.record(VideoPerformance(fps: Double(i))) }
        guard readout.history.count == 60, readout.history.first?.fps == 15 else { throw ViewerError("Unbounded history") }
        print("Media route policy, HEVC access units, pacing, and bounded history passed")
    }

    @MainActor static func check() async throws {
        if CommandLine.arguments.contains("--check-host") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/Applications/TailRemote.app/Contents/MacOS/TailRemote")
            process.arguments = ["url"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let endpoint = try Endpoint(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            let host = try await Signaling(endpoint: endpoint).status()
            guard host.sameDevice == true, !host.displays.isEmpty else { throw ViewerError("Unexpected host metadata") }
            guard AudioLease.localOrigins(for: host).count == host.displays.count else {
                throw ViewerError("The local TailRemote display list and Core Graphics layout differ")
            }
            print("Local host HTTPS, screen positions and same-device detection passed")
        }
        try checkLibrary()
        try await checkReview()
        try checkVideoOptions()
        try await checkServerCompatibility()
        let clock = ContinuousClock.now
        let initial = StreamStartup(start: clock, canRetry: true)
        let other = StreamStartup(start: clock, canRetry: false)
        for time in [0, 6, 7, 10, 11, 14, 15, 16] {
            for checking in [true, false] {
                for video in [true, false] {
                    for controls in [true, false] {
                        let expired = time >= 15 && !(video && controls)
                        let retry = (7...10).contains(time) && checking && !video && !controls
                        let now = clock + .seconds(time)
                        guard initial.action(at: now, checking: checking, video: video, controls: controls) ==
                                (expired ? .timeout : retry ? .retryTransport : .wait),
                              other.action(at: now, checking: checking, video: video, controls: controls) ==
                                (expired ? .timeout : .wait) else { throw ViewerError("Unsafe LAN startup retry") }
                    }
                }
            }
        }
        print("Single transport retry, partial readiness and shared startup deadline passed")
        let session = Session()
        let destination = FoundComputer(name: "test", system: "", tail: nil, direct: nil, nearby: false)
        session.connect(destination, tailscaleOnly: true)
        session.retry()
        guard session.secureOnly else { throw ViewerError("Retry lost the secure route policy") }
        session.disconnect()
        let first = VideoSample(stream: "test", timestamp: 10, frames: 150, decodeSeconds: 1.0,
                                path: "a", receivedBytes: 250_000, sentBytes: 500)
        let next = VideoSample(stream: "test", timestamp: 11.5, frames: 240, decodeSeconds: 1.225,
                               path: "a", roundTripSeconds: 0.012, receivedBytes: 2_000_000, sentBytes: 125_500)
        let idle = VideoSample(stream: "test", timestamp: 12.5, frames: 240, decodeSeconds: 1.225)
        let measure = next.performance(since: first)
        var moved = next
        moved.path = "b"
        var reset = next
        reset.sentBytes = 0
        guard measure.latencyLabel == "12 ms", measure.bandwidthLabel == "10.0 Mbps",
              moved.performance(since: first).mbps == nil, reset.performance(since: first).mbps == nil,
              idle.performance(since: next).latencyLabel == "— ms",
              idle.performance(since: next).bandwidthLabel == "— Mbps",
              measure.decodeLabel == "2.5 ms", measure.fpsLabel == "60 FPS",
              idle.performance(since: next).decodeLabel == "— ms",
              idle.performance(since: next).fpsLabel == "0 FPS",
              first.performance(since: nil) == VideoPerformance(),
              first.performance(since: next) == VideoPerformance(),
              VideoSample(stream: "other", timestamp: 13, frames: 300, decodeSeconds: 2)
                .performance(since: next) == VideoPerformance()
        else { throw ViewerError("Unexpected video readout for variable sample intervals or idle video") }
        _ = NSApplication.shared
        try await checkImprovements()
        let clipboard = TestClipboard()
        defer { clipboard.board.releaseGlobally() }
        let viewer = try Receiver(clipboard: clipboard.sync)
        try await checkDiscovery()
        try checkTitleBar(fullSize: false)
        try checkTitleBar(fullSize: true)
        try checkFocusHandoff()
        let shortcut = ViewerShortcut.standard
        let custom = ViewerShortcut(40, [.option, .command, .capsLock])
        let saved = try JSONEncoder().encode(custom)
        guard shortcut.problem == nil, shortcut.label == "⌃⌥⇧⌘Esc",
              shortcut.matches(53, flags: [.control, .option, .shift, .command, .function]),
              shortcut.matches(53, flags: [], hyper: true),
              !shortcut.matches(53, flags: [.command, .option]),
              !shortcut.matches(48, flags: [], hyper: true),
              custom.label == "⌥⌘K", !custom.matches(40, flags: .option),
              try JSONDecoder().decode(ViewerShortcut.self, from: saved) == custom,
              ViewerShortcut(53, [.command, .option]).problem != nil,
              ViewerShortcut(ShortcutChoice.capture.code, [.control, .option, .shift]).problem != nil,
              ViewerShortcut(ShortcutChoice.full.code, [.command, .control]).problem != nil,
              ViewerShortcut(18, [.command, .control]).problem != nil,
              ViewerShortcut(0, []).problem != nil, ViewerShortcut(122, []).problem == nil,
              ViewerShortcut(56, .command).problem != nil else { throw ViewerError("Viewer shortcut policy failed") }
        print("Hyper Escape, F20 Hyper, custom shortcut persistence and reserved controls passed")
        try await checkDisplays()
        let canvas = DesktopView(frame: CGRect(x: 0, y: 0, width: 960, height: 720))
        canvas.videoSize = CGSize(width: 320, height: 180)
        canvas.attach(viewer)
        canvas.layoutSubtreeIfNeeded()
        guard let video = canvas.subviews.first, let display = video.layer as? AVSampleBufferDisplayLayer,
              video.frame == CGRect(x: 0, y: 90, width: 960, height: 540) else {
            throw ViewerError("Native video view did not fit the remote display")
        }
        try await checkOverlay(canvas, video: video)
        // Non-native input must switch renderers exactly once, even if a
        // second frame arrives before the main queue replaces the view.
        let rotated = RTCVideoFrame(buffer: RTCI420Buffer(width: 320, height: 180),
                                    rotation: ._90, timeStampNs: 0)
        var fallbacks = 0
        let incompatible = DesktopRenderer(output: display.sampleBufferRenderer) { _ in fallbacks += 1 }
        incompatible.renderFrame(rotated)
        incompatible.renderFrame(rotated)
        guard fallbacks == 1 else { throw ViewerError("Metal fallback did not trigger exactly once") }
        let server = TestHost()
        let peer = try Receiver.makePeer(delegate: server)
        defer { canvas.detach(); viewer.close(); peer.close() }
        let source = Receiver.factory.videoSource()
        let track = Receiver.factory.videoTrack(with: source, trackId: "display")
        let capturer = RTCVideoCapturer(delegate: source)
        peer.add(track, streamIds: ["screen"])
        let sdp = try await viewer.offer()
        try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp))
        let reply = try await peer.answer(for: Receiver.constraints)
        let answer = try await Receiver.localSDP(reply, on: peer)
        guard answer.contains("H264/90000") else { throw ViewerError("Expected H264 answer") }
        try await viewer.accept(answer)
        let key = Wire.key("KeyA", down: true, mods: 0)
        var sent = false
        for n in 0..<240 {
            var image: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &image)
            guard let image else { throw ViewerError("Cannot create test frame") }
            CVPixelBufferLockBaseAddress(image, [])
            memset(CVPixelBufferGetBaseAddress(image), Int32(n), CVPixelBufferGetDataSize(image))
            CVPixelBufferUnlockBaseAddress(image, [])
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: image), rotation: ._0,
                                      timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
            source.capturer(capturer, didCapture: frame)
            if viewer.ready && !sent { sent = viewer.send(key) }
            if server.received.last == key && viewer.meter.snapshot.count >= 3 {
                guard let sample = await viewer.videoSample(), sample.frames > 0,
                      sample.decodeSeconds != nil, sample.timestamp > 0,
                      sample.path != nil, (sample.receivedBytes ?? 0) > 0, (sample.sentBytes ?? 0) > 0,
                      sample.roundTripSeconds != nil else {
                    throw ViewerError("Missing WebRTC decoder or network statistics")
                }
                guard display.sampleBufferRenderer.status == .rendering, canvas.subviews.first === video else {
                    throw ViewerError("Native H.264 presentation failed: \(display.sampleBufferRenderer.status.rawValue)")
                }
                print("Native H.264 presentation, decoding time, FPS, selected path RTT, bidirectional bytes and binary input verified")
                let before = server.received.count
                viewer.acknowledgeVideo()
                viewer.acknowledgeVideo()
                viewer.requestPicture()
                viewer.requestPicture()
                try server.send(Data([17, 4]) + Data("grab".utf8))
                for _ in 0..<50 where server.received.count < before + 2 || viewer.cursorShape != "grab" {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard Array(server.received.dropFirst(before)) == [Data("video-ready".utf8), Data("request-keyframe".utf8)],
                      viewer.cursorShape == "grab" else { throw ViewerError("Picture control or cursor delivery") }
                print("One video acknowledgment, keyframe throttling and cursor updates passed over WebRTC")
                try await checkOptionalAudio(viewer, peer: peer)
                try await checkCapture(viewer: viewer, server: server)
                try await clipboard.check(viewer: viewer, server: server)
                try await checkTwoStreams(first: viewer, host: server)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ViewerError("Timed out. Peer \(peer.connectionState.rawValue), frames \(viewer.meter.snapshot.count), input \(sent)")
    }
}

// A key window for local event delivery only. It never enters the window list.
@MainActor private final class InputFixture: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor private func checkTwoStreams(first: Receiver, host: TestHost) async throws {
    let second = try Receiver(linked: true)
    let other = TestHost()
    let peer = try Receiver.makePeer(delegate: other)
    defer { second.close(); peer.close() }
    let source = Receiver.factory.videoSource()
    let track = Receiver.factory.videoTrack(with: source, trackId: "second")
    let capturer = RTCVideoCapturer(delegate: source)
    peer.add(track, streamIds: ["second"])
    try await peer.setRemoteDescription(.init(type: .offer, sdp: try await second.offer()))
    let answer = try await peer.answer(for: Receiver.constraints)
    try await second.accept(Receiver.localSDP(answer, on: peer))
    let rect = CGRect(x: 0, y: 0, width: 960, height: 480)
    let window = InputFixture(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let root = DesktopView(frame: rect)
    let tile = DesktopView(frame: .zero)
    root.attach(first)
    tile.attach(second)
    defer { root.clearCanvas(); tile.detach(); root.detach(); window.close() }
    window.contentView = root
    let rows = ["left", "right"].map {
        Host.Display(id: $0, primary: $0 == "left", isVirtual: false, canRestore: false,
                     width: 320, height: 180, pixelWidth: 320, pixelHeight: 180)
    }
    root.videoSize = CGSize(width: 320, height: 180)
    tile.videoSize = root.videoSize
    root.setCanvas(DisplayCanvas(rows, origins: [:], saved: [:]), primary: "left", others: [("right",tile)])
    root.layoutSubtreeIfNeeded()
    for _ in 0..<180 {
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil,320,180,kCVPixelFormatType_32BGRA,nil,&image)
        guard let image else { throw ViewerError("Missing second test frame") }
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: image), rotation: ._0,
                                  timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        source.capturer(capturer, didCapture: frame)
        if second.ready && second.meter.snapshot.count >= 2 { break }
        try await Task.sleep(for: .milliseconds(40))
    }
    guard first.ready, second.ready, root.target(at: CGPoint(x: 720,y: 240)) === tile,
          root.target(at: CGPoint(x: 240,y: 240)) === root,
          root.target(at: CGPoint(x: 720,y: 20)) == nil,
          !second.receivingAudio else { throw ViewerError("Second stream or hit test failed") }
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 240), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    let start = host.received.count
    root.mouseDown(with: mouse(.leftMouseDown,720))
    guard !root.sendSpace(.previous), !tile.sendSpace(.next) else { throw ViewerError("Space switch while dragging") }
    root.mouseUp(with: mouse(.leftMouseUp,240))
    for _ in 0..<80 where other.received.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
    let down = Wire.pointer(Point(x:32768,y:32768),button:0,down:true,mods:0,sequence:1)
    let up = Wire.pointer(Point(x:0,y:32768),button:0,down:false,mods:0,sequence:2)
    guard other.received == [down,up], host.received.count == start else {
        throw ViewerError("Drag escaped its display or mouse-up was lost")
    }
    // With the companion present, motion travels on the target stream,
    // while the matching mouse-up always belongs to the initial stream.
    root.dragPeers = { [unowned root, unowned tile] in [root, tile] }
    root.canCrossDisplays = true
    for fromLeft in [true, false] {
        let a = fromLeft ? host : other
        let b = fromLeft ? other : host
        let x: CGFloat = fromLeft ? 240 : 720
        let origin = a.received.count, dest = b.received.count
        root.mouseDown(with: mouse(.leftMouseDown,x))
        root.mouseDragged(with: mouse(.leftMouseDragged,960-x))
        root.mouseUp(with: mouse(.leftMouseUp,960-x))
        for _ in 0..<60 where a.received.count < origin+2 || b.received.count < dest+2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard a.received.dropFirst(origin).map({$0.first}) == [2,3],
              b.received.dropFirst(dest).count == 2,
              b.received.dropFirst(dest).allSatisfy({ $0.prefix(6) == Data([1,0,0,128,0,128]) }) else {
            throw ViewerError("Incorrect cross-screen drag routing")
        }
    }
    func verifySpaces(_ view: DesktopView, _ recipient: TestHost, _ idle: TestHost) async throws {
        let before = recipient.received.count, untouched = idle.received.count
        for action in SpaceAction.allCases {
            guard view.sendSpace(action, at: Point(x: 123, y: 456)) else { throw ViewerError("Space send failed") }
        }
        for _ in 0..<60 where recipient.received.count < before + 20 { try await Task.sleep(for: .milliseconds(20)) }
        let packets = Array(recipient.received.dropFirst(before))
        guard packets.count == 20, idle.received.count == untouched else { throw ViewerError("Wrong Space destination") }
        for (index, key) in ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"].enumerated() {
            let start = index * 5
            guard packets[start].prefix(6) == Data([1, 0, 123, 0, 200, 1]),
                  Array(packets[start+1...start+4]) == [
                    Wire.key("ControlLeft", down: true, mods: 2), Wire.key(key, down: true, mods: 2),
                    Wire.key(key, down: false, mods: 2), Wire.key("ControlLeft", down: false, mods: 0)
                  ] else { throw ViewerError("Remote Space pointer or shortcut order") }
        }
    }
    // Drive the same route as the session event filter using samples in
    // memory only. The tests never post events to WindowServer.
    var gesture = SpaceSwipeRoute()
    func sample(_ phase: SpaceSwipe.Phase, x: CGFloat, y: CGFloat = 240, buttons: Int = 0) -> Bool {
        let point = window.convertPoint(toScreen: root.convert(CGPoint(x: x, y: y), to: nil))
        return gesture.handle(.init(axis: .horizontal, phase: phase, distance: -0.32, velocity: 0),
                              in: root, at: point, buttons: buttons, now: 1, reverse: false)
    }
    let prior = (host.received.count, other.received.count)
    guard !sample(.began, x: 720, y: 20), !sample(.began, x: 720, buttons: 1),
          sample(.began, x: 240), sample(.changed, x: 720), sample(.ended, x: 240),
          sample(.began, x: 720), sample(.cancelled, x: 720),
          sample(.began, x: 720, buttons: 8), sample(.ended, x: 720, buttons: 8),
          sample(.began, x: 240), sample(.ended, x: 240) else {
        throw ViewerError("Gesture ownership, thumb button or letterbox routing failed")
    }
    for _ in 0..<60 where host.received.count < prior.0 + 5 || other.received.count < prior.1 + 5 {
        try await Task.sleep(for: .milliseconds(20))
    }
    for batch in [host.received.dropFirst(prior.0), other.received.dropFirst(prior.1)] {
        guard batch.count == 5, batch.first?.prefix(6) == Data([1,0,0,128,0,128]),
              batch.dropFirst(2).first == Wire.key("ArrowRight", down: true, mods: 2) else {
            throw ViewerError("Swipe leaked across panes or sent the wrong direction")
        }
    }
    print("End-to-end swipe targeting, thumb button, cancellation and letterbox checks passed")
    try await verifySpaces(root, host, other)
    try await verifySpaces(tile, other, host)
    root.clearCanvas()
    root.layoutSubtreeIfNeeded()
    guard tile.superview == nil, root.target(at: CGPoint(x:720,y:240)) === root else {
        throw ViewerError("Tile remained active after returning to one display")
    }
    // Two window origins and different video sizes, including a vertical gap.
    let panel = InputFixture(contentRect: CGRect(x: 0, y: 0, width: 640, height: 360),
                             styleMask: .borderless, backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    defer { panel.close() }
    panel.contentView = tile
    tile.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
    tile.layout()
    for pos in [CGPoint(x: 980, y: 70), CGPoint(x: -720, y: -160), CGPoint(x: 45, y: 510)] {
        panel.setFrameOrigin(pos)
        let local = window.convertPoint(fromScreen: panel.convertPoint(toScreen: CGPoint(x: 160, y: 90)))
        let screen = window.convertPoint(toScreen: local)
        guard let p = tile.dragPoint(at: screen), p.x == 16384, p.y == 49151,
              root.dragPoint(at: screen) == nil else { throw ViewerError("Window drag transform failed") }
    }
    try await verifySpaces(tile, other, host)
    print("Ordered Space commands on both panes and a separate window passed")
    // The full-screen edge pauses keyboard capture without dropping a held
    // button. Losing focus must still release the button on the first stream.
    window.contentView = nil
    var toolbarState: CaptureMode.State?
    let stage = StageView(desktop: root) { fullScreen, state in
        toolbarState = fullScreen ? nil : state
        return AnyView(EmptyView())
    }
    window.contentView = stage
    root.frame = rect
    root.layout()
    // Never install a system tap from a test. Simulate the successful start
    // and drive the actual window notifications, shortcut and WebRTC channel.
    guard window.makeFirstResponder(root), toolbarState == .off, !stage.canCapture,
          !root.acceptsFirstMouse(for: mouse(.leftMouseDown, 480)) else {
        throw ViewerError("An inactive window armed capture without opt-in")
    }
    let before = host.received.count
    stage.capture.started()
    stage.refreshToolbar()
    guard let videoArea = stage.trackingAreas.first(where: { $0.owner === stage }),
          let frameArea = stage.superview?.trackingAreas.first(where: { $0.owner === stage }) else {
        throw ViewerError("Missing windowed capture tracking areas")
    }
    stage.handleWindowExit(from: videoArea, at: CGPoint(x: 150, y: rect.height + 4))
    guard toolbarState == .active else { throw ViewerError("Title bar interrupted window capture") }
    stage.handleWindowExit(from: frameArea, at: CGPoint(x: -1, y: 200))
    guard toolbarState == .paused else { throw ViewerError("Window exit retained capture") }
    stage.capture.started()
    root.sendKey(.init(code: 55, down: true, mods: 8))
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    for _ in 0..<60 where host.received.count < before + 2 { try await Task.sleep(for: .milliseconds(20)) }
    let held = [Wire.key("MetaLeft", down: true, mods: 8), Wire.key("MetaLeft", down: false, mods: 0)]
    guard Array(host.received.dropFirst(before)) == held, toolbarState == .paused,
          root.acceptsFirstMouse(for: mouse(.leftMouseDown, 480)),
          !root.acceptsFirstMouse(for: mouse(.leftMouseDown, -10)) else {
        throw ViewerError("Window focus loss failed to release held keys or arm click resume")
    }
    func toggle(repeated: Bool) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option, .shift],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "G",
            charactersIgnoringModifiers: "g", isARepeat: repeated, keyCode: 5)!
    }
    guard root.performKeyEquivalent(with: toggle(repeated: true)), toolbarState == .paused,
          root.performKeyEquivalent(with: toggle(repeated: false)), toolbarState == .off else {
        throw ViewerError("Window capture toggle failed or auto-repeated")
    }
    stage.capture.started()
    NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
    guard toolbarState == .paused else { throw ViewerError("Minimizing kept capture active") }
    root.keyDown(with: toggle(repeated: false))
    guard toolbarState == .off else { throw ViewerError("Window shortcut failed to release capture") }
    stage.capture.started()
    NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
    guard toolbarState == .paused else { throw ViewerError("Application switch kept capture active") }
    stage.leave()
    guard stage.capture.state == .off else { throw ViewerError("Closing kept capture armed") }
    print("Windowed capture, title bar state, held keys, click resume, shortcut, focus, minimize and close passed")
    // Simulate a single-stream switch between two confirmed desktops.
    // The user's grab survives, but no input should hit a stale picture.
    let session = Session()
    stage.session = session
    let startSwitch = host.received.count
    stage.capture.started()
    root.sendKey(.init(code: 55, down: true, mods: 8))
    root.suspendInput(forDisplayChange: true)
    session.readout.switching = true
    root.sendKey(.init(code: 48, down: true, mods: 8))
    root.mouseDown(with: mouse(.leftMouseDown, 480))
    var filter = CapturedKeyboard()
    guard stage.capturesShortcuts, root.captureReady, !root.inputReady,
          !root.sendSpace(.next), sample(.began, x: 480),
          filter.route(.keyDown, code: 48, flags: .command, switching: true) == .send([]),
          filter.route(.keyDown, code: 5, flags: [.control, .option, .shift], switching: true) == .release,
          filter.route(.keyDown, code: 53, flags: [.command, .option], switching: true) == .pass else {
        throw ViewerError("Display change dropped capture, leaked input or blocked release")
    }
    session.readout.switching = false
    guard sample(.ended, x: 480), stage.capturesShortcuts, root.inputReady else {
        throw ViewerError("Display change failed to drain a swipe or restore input")
    }
    root.sendKey(.init(code: 0, down: true, mods: 0))
    root.sendKey(.init(code: 0, down: false, mods: 0))
    for _ in 0..<60 where host.received.count < startSwitch + 4 { try await Task.sleep(for: .milliseconds(20)) }
    guard Array(host.received.dropFirst(startSwitch)) == held + [
        Wire.key("KeyA", down: true, mods: 0), Wire.key("KeyA", down: false, mods: 0)
    ] else { throw ViewerError("Display change replayed input or left Command held") }
    session.readout.stalled = true
    guard !root.captureReady else { throw ViewerError("Capture allowed on stalled display") }
    stage.session = nil
    stage.stopCapture(notify: false)
    print("Continuous capture, safe switch interval, emergency exit, swipe cancellation and fresh input passed")
    let full = DisplayWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    full.isReleasedWhenClosed = false
    defer { full.close() }
    full.stage = stage
    stage.capture.started()
    let count = host.received.count
    root.mouseDown(with: mouse(.leftMouseDown,480))
    stage.pauseCapture(leavingScreen: true)
    guard root.crossing, stage.capture.state == .paused else { throw ViewerError("Crossing lost the held button") }
    full.restorePresentation()
    for _ in 0..<60 where host.received.count < count + 2 { try await Task.sleep(for: .milliseconds(20)) }
    guard !root.crossing, host.received.dropFirst(count).map({ $0.first }) == [2,3] else {
        throw ViewerError("Focus loss leaked a drag")
    }
    // Each display owns its own accumulator. Reliable input flushes pending scrolling.
    for (receiver, remote) in [(first, host), (second, other)] {
        let mark = remote.received.count
        let p = Point(x: 1, y: 2)
        let wheel = WheelSample(point: p, dx: 0, dy: 1, modifiers: 0, pixel: true, phase: 2, momentum: 0)
        for _ in 0..<100 { receiver.scroll(wheel, continuous: true) }
        receiver.send(Wire.pointer(p, button: 0, down: true, mods: 0, sequence: 501))
        receiver.send(Wire.pointer(p, button: 0, down: false, mods: 0, sequence: 502))
        for _ in 0..<50 where remote.received.last?.first != 3 || remote.received.count < mark + 4 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let packets = Array(remote.received.dropFirst(mark))
        guard packets.count >= 4, packets.count < 102, packets.suffix(2).map({ $0.first }) == [2,3],
              packets.dropLast(2).allSatisfy({ $0.first == 4 && $0.count == 15 }) else {
            throw ViewerError("Wheel batching changed button order")
        }
        let dy = packets.dropLast(2).reduce(Float(0)) { sum, data in
            sum + data.withUnsafeBytes { Float(bitPattern: $0.loadUnaligned(fromByteOffset: 11, as: UInt32.self)) }
        }
        guard dy == 100 else { throw ViewerError("Wheel batching lost distance") }
    }
    print("Two real WebRTC channels, wheel bursts, separate windows, full-screen drag, letterbox rejection and release passed")
    if CommandLine.arguments.contains("--check-visibility") {
        try await checkVisibility([first, second])
    }
}

// Opt-in because this test presents two native windows on the signing Mac.
// Ordinary builds never take focus or register a global shortcut.
@MainActor private func checkVisibility(_ streams: [Receiver]) async throws {
    let controller = ViewerVisibility.shared
    controller.start()
    let owners = streams.map { _ in Session() }
    var stages = [StageView]()
    var windows = [NSWindow]()
    defer {
        if NSApp.isHidden { NSApp.unhide(nil) }
        for stage in stages { stage.leave(); stage.desktop.detach() }
        for window in windows { window.contentView = nil; window.close() }
    }
    let screens = NSScreen.screens
    for (i, stream) in streams.enumerated() {
        let window = NSWindow(contentRect: CGRect(x: 80 + i * 50, y: 80 + i * 30, width: 750, height: 430),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered,
                              defer: false, screen: screens[i % screens.count])
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = "TailRove · Display test \(i + 1)"
        let stage = StageView { _, _ in AnyView(EmptyView()) }
        stage.session = owners[i]
        stage.desktop.attach(stream)
        stage.desktop.videoSize = CGSize(width: 320, height: 180)
        window.contentView = stage
        windows.append(window)
        stages.append(stage)
        window.makeKeyAndOrderFront(nil)
    }
    NSApp.activate()
    // Activation can outlast the first layout pass, particularly with Sidecar.
    // Wait for the test window itself before delivering recorder events.
    for _ in 0..<30 {
        try await Task.sleep(for: .milliseconds(100))
        if NSApp.isActive, windows.contains(where: { $0.isKeyWindow }), controller.available { break }
        if NSApp.isActive && NSApp.keyWindow == nil { windows.last?.makeKeyAndOrderFront(nil) }
    }
    guard controller.available, controller.message == nil else {
        throw ViewerError("Shortcut unavailable: " + (controller.message ?? "missing windows"))
    }
    // Exercise the recorder in this test application only. No system key events.
    guard let target = NSApp.keyWindow else { throw ViewerError("No test window for the recorder") }
    func record(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ value: String) async throws {
        controller.beginRecording()
        guard controller.recording, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: target.windowNumber, context: nil, characters: value,
            charactersIgnoringModifiers: value, isARepeat: false, keyCode: code) else {
            throw ViewerError("Shortcut recorder did not start")
        }
        NSApp.postEvent(event, atStart: true)
        try await Task.sleep(for: .milliseconds(80))
    }
    let original = controller.shortcut
    defer { controller.choose(original) }
    try await record(53, [], "\u{1B}")
    guard !controller.recording, controller.shortcut == original else { throw ViewerError("Shortcut cancellation failed") }
    try await record(18, [.control, .command], "1")
    guard controller.recording, controller.message != nil, controller.shortcut == original else {
        throw ViewerError("Display shortcut conflict went undetected")
    }
    controller.cancelRecording()
    try await record(40, [.control, .option, .shift, .command], "K")
    guard !controller.recording, controller.shortcut?.label == "⌃⌥⇧⌘K", controller.message == nil else {
        throw ViewerError("Custom shortcut recording failed")
    }
    controller.choose(nil)
    guard controller.shortcut == nil, !controller.intercept(40, flags: [], hyper: true, repeated: true) else {
        throw ViewerError("Disabled shortcut intercepted input")
    }
    controller.choose(.standard)
    guard controller.shortcut == .standard, controller.message == nil else { throw ViewerError("Default shortcut restore failed") }
    print("Native shortcut recording, cancellation, conflict, disabling and restore passed")
    // Restore each of the two borderless windows as the active viewer.
    for (count, focus) in [(0, 0), (1, 0), (2, 1), (2, 0), (2, 1)] {
        if count > 0, !(stages[count - 1].desktop.window is DisplayWindow) {
            stages[count - 1].toggleDisplay()
        }
        // AppKit may still be moving the borderless child to its display.
        // Establish focus before testing the shortcut, never during restore.
        guard let requested = stages[focus].desktop.window else { throw ViewerError("Missing viewer") }
        for _ in 0..<8 {
            requested.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(180))
            if NSApp.keyWindow === requested { break }
        }
        let panels = stages.compactMap { $0.desktop.window }
        let frames = (windows + panels).map(\.frame)
        guard panels.count == 2, panels.filter({ $0 is DisplayWindow }).count == count else {
            throw ViewerError("Expected \(count) full-screen windows")
        }
        if screens.count > 1, panels[0].screen == panels[1].screen {
            throw ViewerError("Both test windows appeared on the same display")
        }
        let key = NSApp.keyWindow
        guard key === panels[focus] else { throw ViewerError("Could not focus display \(focus + 1) before hiding (\(count) full screens, active: \(NSApp.isActive))") }
        stages[0].desktop.sendKey(.init(code: 55, down: true, mods: 8))
        if count == 2 {
            guard controller.intercept(53, flags: [], hyper: true, repeated: false) else {
                throw ViewerError("Captured Hyper Escape missed")
            }
        } else { controller.toggle() }
        // Wait for AppKit to finish hiding both screens, including Sidecar.
        try await Task.sleep(for: .milliseconds(250))
        for _ in 0..<12 {
            if NSApp.isHidden, controller.hidden, !panels.contains(where: \.isVisible) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard NSApp.isHidden, controller.hidden, !panels.contains(where: \.isVisible) else {
            throw ViewerError("Failed to hide \(count) full screens: hidden=\(NSApp.isHidden), controller=\(controller.hidden), visible=\(panels.map(\.isVisible))")
        }
        guard !stages[0].desktop.busy else { throw ViewerError("Remote input still held after hiding") }
        guard streams.allSatisfy(\.ready) else { throw ViewerError("Stream dropped after hiding") }
        guard !NSApp.presentationOptions.contains(.hideDock) else { throw ViewerError("Dock still hidden after hiding") }
        controller.toggle()
        try await Task.sleep(for: .milliseconds(300))
        for _ in 0..<12 where NSApp.keyWindow !== key {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard !NSApp.isHidden, !controller.hidden, streams.allSatisfy(\.ready), panels.allSatisfy(\.isVisible),
              stages.compactMap({ $0.desktop.window }) == panels else {
            throw ViewerError("Viewer visibility, streams or windows changed for \(count) full screens")
        }
        let restored = (windows + panels).map(\.frame)
        guard restored == frames else {
            throw ViewerError("Placement changed for \(count) full screens: \(frames) → \(restored)")
        }
        guard let key, NSApp.keyWindow === key else {
            let all = windows + panels
            let before = all.firstIndex { $0 === key } ?? -1
            let after = all.firstIndex { $0 === NSApp.keyWindow } ?? -1
            throw ViewerError("Focus changed for \(count) full screens: \(before) → \(after), active: \(NSApp.isActive)")
        }
    }
    print("Native hide and restore passed with two WebRTC streams, regular, mixed and dual full-screen windows on \(screens.count) local displays")
}
