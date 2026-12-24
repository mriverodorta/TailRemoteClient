import SwiftUI
import AVFoundation
import WebRTC

struct Desktop: NSViewRepresentable {
    let session: Session
    let size: CGSize
    // The window title bar has no keyboard capture control.
    let toolbar: (CaptureMode.State?) -> AnyView
    func makeNSView(context: Context) -> StageView {
        let view = StageView(toolbar: toolbar)
        view.session = session
        session.surface = view.desktop
        view.desktop.attach(session.receiver)
        return view
    }
    func updateNSView(_ view: StageView, context: Context) {
        view.desktop.videoSize = size
        view.desktop.needsLayout = true
        view.updateToolbar(toolbar)
    }
    static func dismantleNSView(_ view: StageView, coordinator: ()) {
        view.restoreWindow()
        view.leave()
        view.desktop.detach()
    }
}

// WebRTC already schedules decoded frames. Pass VideoToolbox surfaces straight
// to AVFoundation instead of converting each frame to I420 and uploading it.
final class DesktopRenderer: NSObject, RTCVideoRenderer {
    private let output: AVSampleBufferVideoRenderer
    private var format: CMVideoFormatDescription?
    private var fallback: ((RTCVideoFrame) -> Void)?

    init(output: AVSampleBufferVideoRenderer, fallback: @escaping (RTCVideoFrame) -> Void) {
        self.output = output
        self.fallback = fallback
    }

    func setSize(_ size: CGSize) {}

    // A single video track delivers frames serially, outside the main thread.
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let fallback else { return }
        guard frame.rotation == ._0, let buffer = frame.buffer as? RTCCVPixelBuffer,
              !buffer.requiresCropping(),
              frame.width == CVPixelBufferGetWidth(buffer.pixelBuffer),
              frame.height == CVPixelBufferGetHeight(buffer.pixelBuffer),
              output.status != .failed else {
            self.fallback = nil
            fallback(frame)
            return
        }
        // Don't queue stale frames if the display can't keep up.
        guard output.isReadyForMoreMediaData else { return }
        let image = buffer.pixelBuffer
        do {
            let description: CMVideoFormatDescription
            if let format, format.matchesImageBuffer(image) {
                description = format
            } else {
                description = try CMVideoFormatDescription(imageBuffer: image)
                format = description
            }
            let timing = CMSampleTimingInfo(duration: .invalid,
                presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: image, formatDescription: description, sampleTiming: timing)
            sample.sampleAttachments[0][.displayImmediately] = true
            output.enqueue(sample)
        } catch {
            self.fallback = nil
            fallback(frame)
        }
    }
}

final class DesktopView: NSView {
    weak var stage: StageView?
    private var video = NSView(frame: .zero)
    private var renderer: RTCVideoRenderer?
    private var receiver: Receiver?
    var inputReady: Bool { receiver?.ready == true }
    private var keys = Set<UInt16>()
    private var paste: Task<Void, Never>?
    private var deferredKeys = [CapturedKeyboard.Stroke]()
    private var notice: NSView?
    private var dismissNotice: Task<Void, Never>?
    private var buttons = Set<UInt8>()
    private var last = Point(x: 0, y: 0)
    private var sequence: UInt32 = 0
    var videoSize = CGSize.zero
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    func attach(_ rtc: Receiver?) {
        receiver = rtc
        rtc?.clipboard?.onError = { [weak self] in self?.showNotice($0) }
        addSubview(video)
        guard let rtc else { return }
        let display = AVSampleBufferDisplayLayer()
        display.videoGravity = .resizeAspect
        video.layer = display
        video.wantsLayer = true
        let direct = DesktopRenderer(output: display.sampleBufferRenderer) { [weak self, weak rtc] frame in
            DispatchQueue.main.async { [weak self, weak rtc] in
                guard let self, let rtc, self.receiver === rtc,
                      let current = self.renderer as? DesktopRenderer else { return }
                rtc.track.remove(current)
                // Layer-hosting views cannot contain subviews. Replace the
                // entire view and preserve the input surface's geometry.
                let metal = RTCMTLNSVideoView(frame: self.video.frame)
                self.replaceSubview(self.video, with: metal)
                self.video = metal
                self.renderer = metal
                metal.renderFrame(frame)
                rtc.track.add(metal)
            }
        }
        renderer = direct
        rtc.track.add(direct)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    func detach() {
        (window as? DisplayWindow)?.stopCapture()
        releaseInput()
        receiver?.clipboard?.cancelCopy()
        receiver?.clipboard?.onError = nil
        dismissNotice?.cancel()
        notice?.removeFromSuperview()
        if let renderer { receiver?.track.remove(renderer) }
        renderer = nil
        video.removeFromSuperview()
        video = NSView(frame: .zero)
        receiver = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func layout() {
        super.layout()
        video.frame = Geometry.fit(videoSize, in: bounds)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { releaseInput(); return }
        window.makeFirstResponder(self)
        NotificationCenter.default.addObserver(self, selector: #selector(releaseInput),
            name: NSWindow.didResignKeyNotification, object: window)
    }

    override func resignFirstResponder() -> Bool {
        (window as? DisplayWindow)?.pauseCapture()
        releaseInput()
        return super.resignFirstResponder()
    }

    func releaseKeys() {
        paste?.cancel()
        paste = nil
        deferredKeys.removeAll()
        for code in keys.sorted() {
            if let name = Keyboard.keys[code] { receiver?.send(Wire.key(name, down: false, mods: 0)) }
        }
        keys.removeAll()
    }

    @objc func releaseInput() {
        releaseKeys()
        for button in buttons {
            sequence &+= 1
            receiver?.send(Wire.pointer(last, button: button, down: false, mods: 0, sequence: sequence))
        }
        buttons.removeAll()
    }

    private func key(_ event: NSEvent, down: Bool) {
        sendKey(.init(code: event.keyCode, down: down, mods: event.modifierFlags.wireBits,
                      repeated: event.type == .keyDown && event.isARepeat))
    }

    func sendKey(_ stroke: CapturedKeyboard.Stroke) {
        if paste != nil {
            deferredKeys.append(stroke)
            return
        }
        if stroke.down, stroke.mods & 15 == 8, let clipboard = receiver?.clipboard {
            switch stroke.code {
            case 7, 8: // Command-X / Command-C
                if !stroke.repeated { clipboard.expectCopy() }
            case 9: // Command-V
                guard !stroke.repeated else { return }
                if let change = clipboard.localChange {
                    paste = Task { [weak self] in
                        do {
                            try await clipboard.upload(change: change)
                            guard !Task.isCancelled else { return }
                            self?.forward(stroke)
                        } catch {
                            guard !Task.isCancelled else { return }
                            // Never submit a partial command after a failed paste.
                            self?.releaseKeys()
                            self?.showNotice((error as? ViewerError)?.message ?? "Could not send clipboard text.")
                            return
                        }
                        self?.finishPaste()
                    }
                    return
                }
            default: break
            }
        }
        forward(stroke)
    }

    // Preserve Command-V, V-up, Command-up and subsequent typing in order
    // while the host is setting its pasteboard. Never paste after a failed write.
    private func finishPaste() {
        paste = nil
        let waiting = deferredKeys
        deferredKeys.removeAll()
        for stroke in waiting { sendKey(stroke) }
    }

    private func forward(_ stroke: CapturedKeyboard.Stroke) {
        guard let name = Keyboard.keys[stroke.code] else { return }
        if stroke.down { keys.insert(stroke.code) }
        else if keys.remove(stroke.code) == nil { return }
        receiver?.send(Wire.key(name, down: stroke.down, mods: stroke.mods, repeated: stroke.repeated))
    }

    func showNotice(_ message: String) {
        dismissNotice?.cancel()
        notice?.removeFromSuperview()
        let label = NSHostingView(rootView: Text(message).font(.body.weight(.medium))
            .foregroundStyle(.white).padding(.horizontal, 18).padding(.vertical, 10)
            .background(.black.opacity(0.85), in: Capsule()))
        let size = label.fittingSize
        label.frame = NSRect(x: bounds.midX - size.width / 2, y: 80, width: size.width, height: size.height)
        label.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(label)
        notice = label
        dismissNotice = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.notice?.removeFromSuperview()
            self?.notice = nil
        }
    }

    func sendCommand(_ event: NSEvent) {
        // Keep a physically held Command down across repeated Tab presses.
        // A key equivalent can also arrive without a preceding flagsChanged.
        let needsCommand = !keys.contains(54) && !keys.contains(55)
        let mods = event.modifierFlags.wireBits
        if needsCommand { sendKey(.init(code: 55, down: true, mods: mods)) }
        key(event, down: true)
        key(event, down: false)
        if needsCommand { sendKey(.init(code: 55, down: false, mods: mods & ~8)) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard let flag = Keyboard.modifiers[event.keyCode] else { return }
        key(event, down: event.modifierFlags.contains(flag) && !keys.contains(event.keyCode))
    }
    override func keyDown(with event: NSEvent) {
        if Keyboard.systemVolume(event.keyCode) { super.keyDown(with: event); return }
        key(event, down: true)
    }
    override func keyUp(with event: NSEvent) {
        if Keyboard.systemVolume(event.keyCode) { super.keyUp(with: event); return }
        key(event, down: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.contains(.command), Keyboard.keys[event.keyCode] != nil else { return false }
        // Keep Quit, Close and full-screen controls on the viewing Mac.
        if event.keyCode == 3 && event.modifierFlags.contains(.control) {
            stage?.toggleDisplay()
            return true
        }
        if [12,13,48].contains(event.keyCode) { return false }
        sendCommand(event)
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event, (window as? DisplayWindow)?.capture.state == .paused,
              (superview as? OverlaySurface)?.covers(event.locationInWindow) != true else { return false }
        return video.frame.contains(convert(event.locationInWindow, from: nil))
    }

    private func pointer(_ event: NSEvent, down: Bool? = nil) {
        if buttons.isEmpty, (superview as? OverlaySurface)?.covers(event.locationInWindow) == true { return }
        let location = convert(event.locationInWindow, from: nil)
        guard let p = Geometry.point(location, video.frame, clamp: !buttons.isEmpty) else { return }
        if down == true, (0...2).contains(event.buttonNumber), video.frame.contains(location),
           let display = window as? DisplayWindow, display.capture.state == .paused {
            display.resumeCapture(on: .click)
        }
        guard window?.isKeyWindow == true else { return }
        var button: UInt8?
        if let down {
            guard (0...2).contains(event.buttonNumber) else { return }
            let b: UInt8 = [0,2,1][event.buttonNumber]
            if down {
                // A delayed paste must not follow focus into another remote app.
                if paste != nil { releaseKeys() }
                window?.makeFirstResponder(self)
                buttons.insert(b)
            } else if buttons.remove(b) == nil { return }
            button = b
        }
        last = p
        sequence &+= 1
        receiver?.send(Wire.pointer(p, button: button, down: down ?? false,
                                    mods: event.modifierFlags.wireBits, sequence: sequence),
                       motion: button == nil && buttons.isEmpty)
    }

    override func mouseMoved(with event: NSEvent) { pointer(event) }
    override func mouseDragged(with event: NSEvent) { pointer(event) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event) }
    override func mouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func mouseUp(with event: NSEvent) { pointer(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { pointer(event, down: false) }
    override func scrollWheel(with event: NSEvent) {
        guard window?.isKeyWindow == true,
              (superview as? OverlaySurface)?.covers(event.locationInWindow) != true,
              let p = Geometry.point(convert(event.locationInWindow, from: nil), video.frame) else { return }
        receiver?.send(Wire.wheel(p, dx: -Float(event.scrollingDeltaX), dy: -Float(event.scrollingDeltaY),
                                  mods: event.modifierFlags.wireBits, pixel: event.hasPreciseScrollingDeltas))
    }
}
