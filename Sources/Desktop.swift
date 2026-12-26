import TailRoveCore
import SwiftUI
import AVFoundation
import WebRTC

struct Desktop: NSViewRepresentable {
    let session: Session
    let size: CGSize
    let toolbar: (Bool, CaptureMode.State) -> AnyView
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

final class DesktopView: NSView {
    weak var stage: StageView?
    weak var tileSession: Session?
    private var canvas: DisplayCanvas?
    private var primaryID = ""
    private var tiles = [(String, DesktopView)]()
    private weak var dragTarget: DesktopView?
    var dragPeers: (() -> [DesktopView])?
    var canCrossDisplays = false
    private(set) var crossing = false
    private weak var lastCrossed: DesktopView?
    var fittingVideoSize: CGSize { canvas?.size ?? videoSize }
    private var video = NSView(frame: .zero)
    private var renderer: RTCVideoRenderer?
    private var receiver: Receiver?
    private var readout: VideoReadout? { (stage?.session ?? tileSession)?.readout }
    var switchingDisplay: Bool { readout?.switching == true }
    // The active filter stays installed while the video changes, but the
    // transport must never receive input for an unconfirmed display.
    var captureReady: Bool {
        receiver?.ready == true && readout?.stalled != true && readout?.rendererBlocked != true
    }
    var inputReady: Bool { captureReady && !switchingDisplay }
    func suspendInput(forDisplayChange: Bool = false) {
        if stage != nil {
            if forDisplayChange { stage?.prepareDisplaySwitch() }
            else { stage?.stopCapture() }
        } else if let root = superview as? DesktopView {
            root.releaseInput()
        }
        releaseInput()
        if receiver?.linked != true { receiver?.clipboard?.cancelCopy() }
    }
    private var keys = Set<UInt16>()
    private var paste: Task<Void, Never>?
    private var deferredKeys = [CapturedKeyboard.Stroke]()
    private var notice: NSView?
    private var dismissNotice: Task<Void, Never>?
    private weak var pinchTarget: DesktopView?
    private var pinchPoint = Point(x: 0, y: 0)
    private var buttons = Set<UInt8>()
    var busy: Bool { pinchTarget != nil || receiver?.clipboard?.transfers?.busy == true || paste != nil || !buttons.isEmpty || crossing || !keys.isEmpty }
    private var pointerArea: NSTrackingArea?
    private var last = Point(x: 0, y: 0)
    private var sequence: UInt32 = 0
    var videoSize = CGSize.zero
    private var pan = CGPoint.zero
    private var hud: NSTextField?

    func resetViewport() { pan = .zero; needsLayout = true }
    func updateHUD() {
        guard let readout, readout.showHUD else { hud?.removeFromSuperview(); hud = nil; return }
        let label = hud ?? NSTextField(labelWithString: "")
        if hud == nil {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = .white
            label.drawsBackground = true
            label.backgroundColor = .black.withAlphaComponent(0.72)
            addSubview(label)
            hud = label
        }
        let value = readout.value
        label.stringValue = "  " + [value.fpsLabel, value.latencyLabel, value.bandwidthLabel].joined(separator: "  ·  ") + "  "
        label.sizeToFit()
        needsLayout = true
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    var usesMetal: Bool { renderer is RTCMTLNSVideoView }

    var visibleForPlayback: Bool {
        guard let window else { return false }
        return window.occlusionState.contains(.visible) && !window.isMiniaturized && !isHiddenOrHasHiddenAncestor
    }

    func resetPresentation() {
        (video.layer as? AVSampleBufferDisplayLayer)?.sampleBufferRenderer.flush()
    }

    func presentationCounts() async -> (displayed: Int, dropped: Int)? {
        if #available(macOS 14.4, *), let display = video.layer as? AVSampleBufferDisplayLayer,
           let metrics = await display.sampleBufferRenderer.videoPerformanceMetrics {
            return (max(0, metrics.totalNumberOfFrames - metrics.numberOfDroppedFrames),
                    metrics.numberOfDroppedFrames)
        }
        return nil
    }

    func attach(_ rtc: Receiver?) {
        receiver = rtc
        if rtc?.clipboard?.transfers != nil { registerForDraggedTypes([.fileURL]) }
        rtc?.onCursor = { [weak self] in
            guard let self else { return }
            let root = self.superview as? DesktopView ?? self
            guard let window = root.window, window.isKeyWindow else { return }
            let point = window.mouseLocationOutsideOfEventStream
            guard (root.superview as? OverlaySurface)?.covers(point) != true,
                  root.target(at: root.convert(point, from: nil)) === self else { return }
            self.applyCursor()
        }
        if rtc?.linked != true {
            rtc?.clipboard?.onError = { [weak self] in self?.showNotice($0) }
        }
        clipsToBounds = true
        addSubview(video)
        updateHUD()
        guard let rtc else { return }
        let display = AVSampleBufferDisplayLayer()
        display.videoGravity = .resizeAspect
        video.layer = display
        video.wantsLayer = true
        let direct = DesktopRenderer(output: display.sampleBufferRenderer, meter: rtc.renderMeter) { [weak self, weak rtc] frame in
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
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        pointerArea = area
        addTrackingArea(area)
        if window != nil { observeFocus() }
    }

    func detach() {
        hud?.removeFromSuperview()
        hud = nil
        unregisterDraggedTypes()
        receiver?.onCursor = nil
        if let pointerArea { removeTrackingArea(pointerArea); self.pointerArea = nil }
        stage?.stopCapture(notify: false)
        releaseInput()
        if receiver?.linked != true { receiver?.clipboard?.cancelCopy() }
        if receiver?.linked != true { receiver?.clipboard?.onError = nil }
        hideNotice()
        if let renderer { receiver?.track.remove(renderer) }
        renderer = nil
        video.removeFromSuperview()
        video = NSView(frame: .zero)
        receiver = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func layout() {
        super.layout()
        let root = canvas?.frame(primaryID, in: bounds) ?? bounds
        if readout?.actualPixels == true, canvas == nil, !(superview is DesktopView), let window {
            video.frame = Geometry.actual(videoSize, in: root, scale: window.backingScaleFactor, offset: &pan)
        } else { video.frame = Geometry.fit(videoSize, in: root) }
        if let hud { hud.setFrameOrigin(CGPoint(x: root.minX + 8, y: max(root.minY, root.maxY - hud.frame.height - 10))) }
        if let canvas {
            for (id, tile) in tiles {
                tile.frame = canvas.frame(id, in: bounds)
                tile.needsLayout = true
            }
        }
    }

    func setCanvas(_ layout: DisplayCanvas, primary: String, others: [(String, DesktopView)]) {
        releaseInput()
        canvas = layout
        primaryID = primary
        tiles = others
        for (_, tile) in tiles where tile.superview !== self {
            addSubview(tile, positioned: .above, relativeTo: video)
        }
        needsLayout = true
        stage?.resizeAudioControls()
    }

    func clearCanvas() {
        guard canvas != nil else { return }
        releaseInput()
        for (_, tile) in tiles { tile.removeFromSuperview() }
        tiles.removeAll()
        canvas = nil
        needsLayout = true
        stage?.resizeAudioControls()
    }

    // The original stream owns the press and its matching release. Only
    // motion can cross, and only after the remote companion acknowledges.
    func target(at location: CGPoint) -> DesktopView? {
        if !buttons.isEmpty { return dragTarget ?? self }
        if video.frame.contains(location) { return self }
        for (_, tile) in tiles where tile.frame.contains(location) {
            if tile.video.frame.contains(tile.convert(location, from: self)) { return tile }
        }
        return nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeFocus()
    }

    private func observeFocus() {
        NotificationCenter.default.removeObserver(self)
        guard let window else { releaseInput(); return }
        guard tileSession == nil || stage != nil else { return }
        window.makeFirstResponder(self)
        NotificationCenter.default.addObserver(self, selector: #selector(releaseInput),
            name: NSWindow.didResignKeyNotification, object: window)
    }

    override func resignFirstResponder() -> Bool {
        stage?.pauseCapture()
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
        receiver?.finishInput()
        for (_, tile) in tiles { tile.receiver?.finishInput() }
        endPinch()
        releaseKeys()
        for button in buttons {
            let target = dragTarget ?? self
            target.sequence &+= 1
            target.receiver?.send(Wire.pointer(last, button: button, down: false, mods: 0, sequence: target.sequence))
        }
        buttons.removeAll()
        crossing = false
        lastCrossed = nil
        dragTarget = nil
    }

    private func key(_ event: NSEvent, down: Bool) {
        sendKey(.init(code: event.keyCode, down: down, mods: event.modifierFlags.wireBits,
                      repeated: event.type == .keyDown && event.isARepeat))
    }

    func sendKey(_ stroke: CapturedKeyboard.Stroke) {
        guard stage?.session?.readout.inputBlocked != true else { return }
        for (_, tile) in tiles { tile.receiver?.finishInput() }
        if paste != nil {
            deferredKeys.append(stroke)
            return
        }
        if stroke.down, stroke.mods & 15 == 8, let clipboard = receiver?.clipboard {
            switch stroke.code {
            case 7, 8: // Command-X / Command-C
                if !stroke.repeated { clipboard.expectCopy(source: self) }
            case 9: // Command-V
                guard !stroke.repeated else { return }
                if let change = clipboard.localChange {
                    if clipboard.offerTransfer(change: change, from: self) { return }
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

    func hideNotice() {
        dismissNotice?.cancel()
        dismissNotice = nil
        notice?.removeFromSuperview()
        notice = nil
    }

    func showNotice(_ message: String) {
        hideNotice()
        let label = NSHostingView(rootView: Text(message).font(.body.weight(.medium))
            .multilineTextAlignment(.center).frame(maxWidth: max(1, bounds.width - 64))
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
    private func handleCaptureShortcut(_ event: NSEvent) -> Bool {
        guard let stage, window?.firstResponder === self, event.type == .keyDown,
              Keyboard.route(event.keyCode, flags: event.modifierFlags, capture: stage.capturesShortcuts) == .toggle else { return false }
        if !event.isARepeat { stage.toggleShortcuts() }
        return true
    }

    // AppKit can commit a whole grapheme, including via the Character Viewer.
    // Keep physical shortcut chords and the existing capture path intact.
    override func insertText(_ insertString: Any) {
        let value = (insertString as? NSAttributedString)?.string ?? (insertString as? String)
        guard inputReady, window?.isKeyWindow == true, window?.firstResponder === self,
              paste == nil, let value, let data = Wire.text(value) else { return }
        receiver?.send(data)
    }

    override func keyDown(with event: NSEvent) {
        if handleCaptureShortcut(event) { return }
        if Keyboard.systemVolume(event.keyCode) { super.keyDown(with: event); return }
        if event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty,
           let value = event.characters, value.unicodeScalars.contains(where: { !$0.isASCII }),
           value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xf700...0xf8ff).contains($0.value) }) {
            insertText(value)
            return
        }
        key(event, down: true)
    }
    override func keyUp(with event: NSEvent) {
        if Keyboard.systemVolume(event.keyCode) { super.keyUp(with: event); return }
        key(event, down: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleCaptureShortcut(event) { return true }
        guard window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.contains(.command), Keyboard.keys[event.keyCode] != nil else { return false }
        if stage?.session?.readout.displayShortcut(event.keyCode, flags: event.modifierFlags, repeated: event.isARepeat) == true {
            return true
        }
        // Keep Quit, Close and full-screen controls on the viewing Mac.
        if Keyboard.route(event.keyCode, flags: event.modifierFlags, capture: stage?.capturesShortcuts == true) == .exit {
            stage?.toggleDisplay()
            return true
        }
        if [12,13,48].contains(event.keyCode) { return false }
        sendCommand(event)
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event, stage?.capture.state == .paused,
              (superview as? OverlaySurface)?.covers(event.locationInWindow) != true else { return false }
        return target(at: convert(event.locationInWindow, from: nil)) != nil
    }

    // Send pointer placement and the entire shortcut on one ordered input
    // channel. Mission Control chooses a display from the remote pointer.
    @discardableResult
    func sendSpace(_ action: SpaceAction, at position: Point = Point(x: 32768, y: 32768)) -> Bool {
        guard inputReady, !busy, (superview as? DesktopView)?.busy != true, let receiver else { return false }
        sequence &+= 1
        guard receiver.send(Wire.pointer(position, mods: 0, sequence: sequence)),
              receiver.send(Wire.key("ControlLeft", down: true, mods: 2)) else { return false }
        let down = receiver.send(Wire.key(action.key, down: true, mods: 2))
        let up = receiver.send(Wire.key(action.key, down: false, mods: 2))
        let released = receiver.send(Wire.key("ControlLeft", down: false, mods: 0))
        return down && up && released
    }

    func dragPoint(at screen: CGPoint) -> Point? {
        guard inputReady, let window else { return nil }
        let local = window.convertPoint(fromScreen: screen)
        guard (window.contentView as? OverlaySurface)?.covers(local) != true else { return nil }
        return Geometry.point(convert(local, from: nil), video.frame)
    }

    // AppKit continues delivering a drag to the window that received mouseDown.
    // Convert through screen space so tiled views, independent windows, Retina
    // backing scales and negative monitor origins all use the same hit test.
    private func forwardDrag(_ event: NSEvent, from origin: DesktopView) -> Bool {
        guard let window, let peers = dragPeers?(), peers.contains(where: { $0 === origin }) else { return false }
        let screen = window.convertPoint(toScreen: event.locationInWindow)
        let front = peers.contains { $0.window !== window } ? NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) : nil
        for view in peers {
            guard let panel = view.window, front == nil || panel.windowNumber == front,
                  let point = view.dragPoint(at: screen) else { continue }
            if view === origin {
                if lastCrossed != nil && event.type == .leftMouseUp {
                    view.sendDragMotion(point, event)
                }
                lastCrossed = nil
                return false
            }
            view.sendDragMotion(point, event)
            lastCrossed = view
            return true
        }
        // Keep the last destination across window chrome or letterbox gaps.
        return lastCrossed != nil
    }

    private func sendDragMotion(_ point: Point, _ event: NSEvent) {
        sequence &+= 1
        receiver?.send(Wire.pointer(point, mods: event.modifierFlags.wireBits, sequence: sequence))
    }

    private func pointer(_ event: NSEvent, down: Bool? = nil) {
        guard inputReady else { return }
        if down != nil { for (_, tile) in tiles { tile.receiver?.finishInput() } }
        if buttons.isEmpty, (superview as? OverlaySurface)?.covers(event.locationInWindow) == true { return }
        let location = convert(event.locationInWindow, from: nil)
        if event.type == .mouseMoved, target(at: location) == nil { NSCursor.arrow.set(); return }
        guard let target = target(at: location), target.inputReady || down == false,
              let p = Geometry.point(target.convert(location, from: self), target.video.frame, clamp: !buttons.isEmpty)
        else { return }
        if down == true, (0...2).contains(event.buttonNumber),
           let stage, stage.capture.state == .paused {
            stage.resumeCapture(on: .click)
        }
        guard window?.isKeyWindow == true else { return }
        if crossing, buttons == [0], event.type == .leftMouseDragged || event.type == .leftMouseUp {
            if forwardDrag(event, from: target), down == nil { return }
        }
        if event.type == .mouseMoved { target.applyCursor() }
        var button: UInt8?
        if let down {
            guard let b = Self.mouseButton(event.buttonNumber, extended: !down || stage?.session?.options.extraButtons == true) else { return }
            if down {
                // A delayed paste must not follow focus into another remote app.
                if paste != nil { releaseKeys() }
                window?.makeFirstResponder(self)
                if target !== self { dragTarget = target }
                crossing = buttons.isEmpty && b == 0 && canCrossDisplays && dragPeers != nil
                buttons.insert(b)
            } else if buttons.remove(b) == nil { return }
            button = b
        }
        last = p
        if buttons.isEmpty { dragTarget = nil; lastCrossed = nil; crossing = false }
        target.sequence &+= 1
        target.receiver?.send(Wire.pointer(p, button: button, down: down ?? false,
                                    mods: event.modifierFlags.wireBits, sequence: target.sequence),
                       motion: button == nil && buttons.isEmpty)
    }

    override func mouseMoved(with event: NSEvent) {
        if tileSession == nil || stage != nil { pointer(event) }
    }
    override func mouseDragged(with event: NSEvent) { pointer(event) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event) }
    override func mouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func mouseUp(with event: NSEvent) { pointer(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { pointer(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { pointer(event, down: false) }
    func displayLabel(_ display: String) -> String {
        guard let rows = readout?.displays, let index = rows.firstIndex(where: { $0.id == display })
        else { return "Selected display" }
        return rows[index].label(index + 1)
    }
    func canDrop(on display: String) -> Bool {
        guard inputReady else { return false }
        if readout?.activeDisplay == display { return true }
        return tiles.contains { $0.0 == display && $0.1.inputReady }
    }

    private func destination(_ sender: NSDraggingInfo) -> (FileTransfers, DropPoint)? {
        let location = sender.draggingLocation
        guard inputReady, sender.draggingSourceOperationMask.contains(.copy),
              (superview as? OverlaySurface)?.covers(location) != true,
              let tile = target(at: convert(location, from: nil)), tile.inputReady,
              let transfers = tile.receiver?.clipboard?.transfers, !transfers.busy,
              let id = tile.readout?.activeDisplay,
              let point = Geometry.point(tile.convert(location, from: nil), tile.video.frame) else { return nil }
        return (transfers, DropPoint(point, display: id))
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        destination(sender) == nil ? [] : .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let (transfers, point) = destination(sender),
              let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty else { return false }
        transfers.send(files, from: self, drop: point)
        return true
    }

    static func mouseButton(_ number: Int, extended: Bool) -> UInt8? {
        guard (0...(extended ? 4 : 2)).contains(number) else { return nil }
        return [0, 2, 1, 3, 4][number]
    }

    private func applyCursor() {
        let shape: NSCursor = switch receiver?.cursorShape {
        case "text": .iBeam
        case "pointer": .pointingHand
        case "grab": .openHand
        case "grabbing": .closedHand
        case "crosshair": .crosshair
        case "not-allowed": .operationNotAllowed
        case "ew-resize": .resizeLeftRight
        case "ns-resize": .resizeUpDown
        default: .arrow
        }
        if NSCursor.current !== shape { shape.set() }
    }

    private func endPinch() {
        pinchTarget?.receiver?.send(Wire.magnify(pinchPoint, phase: 2, amount: 0))
        pinchTarget = nil
    }

    override func magnify(with event: NSEvent) {
        if event.phase.contains(.began) { endPinch() }
        if event.phase.contains(.cancelled) || event.phase.contains(.ended) { endPinch(); return }
        guard inputReady, window?.isKeyWindow == true, event.magnification.isFinite,
              (superview as? OverlaySurface)?.covers(event.locationInWindow) != true,
              let tile = target(at: convert(event.locationInWindow, from: nil)), tile.inputReady,
              let point = Geometry.point(tile.convert(event.locationInWindow, from: nil), tile.video.frame)
        else { endPinch(); return }
        if pinchTarget == nil {
            guard event.phase.contains(.began) || event.phase.isEmpty else { return }
            pinchTarget = tile
            tile.receiver?.send(Wire.magnify(point, phase: 0, amount: 0))
        }
        guard pinchTarget === tile else { endPinch(); return }
        pinchPoint = point
        tile.receiver?.send(Wire.magnify(point, phase: 1, amount: Float(event.magnification)))
        if event.phase.isEmpty { endPinch() }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option), readout?.actualPixels == true,
           canvas == nil, !(superview is DesktopView), window?.isKeyWindow == true {
            let delta: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 15
            pan.x += event.scrollingDeltaX * delta
            pan.y += event.scrollingDeltaY * delta
            needsLayout = true
            return
        }
        guard inputReady, window?.isKeyWindow == true,
              (superview as? OverlaySurface)?.covers(event.locationInWindow) != true,
              let target = target(at: convert(event.locationInWindow, from: nil)), target.inputReady,
              let p = Geometry.point(target.convert(event.locationInWindow, from: nil), target.video.frame) else { return }
        let sample = WheelSample(point: p, dx: -Float(event.scrollingDeltaX), dy: -Float(event.scrollingDeltaY),
            modifiers: event.modifierFlags.wireBits, pixel: event.hasPreciseScrollingDeltas,
            phase: event.phase.rawValue, momentum: event.momentumPhase.rawValue)
        let rolling = [event.phase, event.momentumPhase].allSatisfy { $0.isEmpty || $0 == .changed }
        target.receiver?.scroll(sample, continuous: rolling && sample.pixel && buttons.isEmpty)
    }
}
