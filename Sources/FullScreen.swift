import SwiftUI

// Only a successful manual capture arms automatic resume for this window.
@MainActor final class CaptureMode {
    enum State { case off, active, paused }
    private(set) var state: State = .off
    private var pending: Task<Void, Never>?

    func started() { transition(to: .active) }
    func stop() { transition(to: .off) }
    func pause() {
        if state != .off { transition(to: .paused) }
    }

    private func transition(to next: State) {
        pending?.cancel()
        pending = nil
        state = next
    }

    func resume(while eligible: @escaping () -> Bool, focus: () -> Void,
                when ready: @escaping () -> Bool, start: @escaping () -> Void) {
        guard state == .paused else { return }
        pending?.cancel()
        guard eligible() else { return }
        focus()
        guard state == .paused, eligible() else { return }
        if ready() { start(); return }
        // AppKit and Workspace may take a moment to agree on focus. Expire the
        // request so a later app switch cannot start capture by itself.
        pending = Task {
            for _ in 0..<12 {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard !Task.isCancelled, eligible() else { return }
                if ready() { start(); return }
            }
        }
    }
}

// Present the same video view across the panel without a Space transition.
// A connection can also start in an existing native full-screen Space.
@MainActor final class DisplayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    private var previousPresentation: NSApplication.PresentationOptions?
    weak var stage: StageView?
    // The full-screen transition can reset the menu policy after didEnter.
    // Apply it to the active display window, including after switching apps.
    override func becomeKey() {
        super.becomeKey()
        updatePresentation()
    }

    @objc func updatePresentation() {
        // Let AppKit finish making the child key and applying the Space's
        // presentation defaults before setting the viewer's own policy.
        DispatchQueue.main.async { [weak self] in self?.applyPresentation() }
    }

    private func applyPresentation() {
        guard isKeyWindow, isVisible, parent != nil, NSApp.isActive else { return }
        if previousPresentation == nil { previousPresentation = NSApp.presentationOptions }
        // Keep the notch surround and local menu layer behind the remote menu.
        level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
    }

    override func resignKey() {
        restorePresentation()
        super.resignKey()
    }

    @objc func restorePresentation() {
        stage?.pauseCapture()
        stage?.desktop.releaseInput()
        level = .normal
        if let previousPresentation { NSApp.presentationOptions = previousPresentation }
        previousPresentation = nil
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func toggleFullScreen(_ sender: Any?) { stage?.toggleDisplay() }
    override func performClose(_ sender: Any?) { parent?.performClose(sender) }

    override func sendEvent(_ event: NSEvent) {
        if handleShortcut(event) { return }
        if isKeyWindow, let surface = contentView as? OverlaySurface {
            switch event.type {
            case .mouseMoved:
                surface.trackPointer(at: surface.convert(event.locationInWindow, from: nil),
                                     dragging: NSEvent.pressedMouseButtons != 0)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                surface.pointerDown(at: surface.convert(event.locationInWindow, from: nil))
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleShortcut(event) || super.performKeyEquivalent(with: event)
    }

    // AppKit can route a shortcut through either the menu or the key window.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard isKeyWindow, event.type == .keyDown, let stage else { return false }
        if stage.session?.readout.displayShortcut(event.keyCode, flags: event.modifierFlags, repeated: event.isARepeat) == true {
            return true
        }
        switch Keyboard.route(event.keyCode, flags: event.modifierFlags, capture: stage.capturesShortcuts) {
        case .toggle:
            if !event.isARepeat { stage.toggleShortcuts() }
        case .exit:
            if !event.isARepeat { toggleFullScreen(nil) }
        case .remote:
            if event.modifierFlags.contains(.command) {
                stage.desktop.sendCommand(event)
            } else {
                stage.desktop.keyDown(with: event)
            }
        case .standard: return false
        }
        return true
    }
}

// The temporary notice must not swallow the click that resumes capture.
private final class ShortcutNotice<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// Leave the transparent corners, shadow and both sides available to the remote Mac.
private final class ToolbarRegion: NSView {
    var interactive = false

    func containsControl(_ point: NSPoint) -> Bool {
        guard interactive else { return false }
        let rect = frame.insetBy(dx: SessionToolbar.inset, dy: SessionToolbar.inset)
        let radius = rect.height / 2
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).contains(point)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        containsControl(point) ? super.hitTest(point) : nil
    }
}

// Remote menu clicks reach the desktop until the controls appear.
@MainActor final class OverlaySurface: NSView {
    static let edge: CGFloat = 6
    static let barHeight = SessionToolbar.height + 2 * SessionToolbar.inset
    let bar: NSView
    private let region = ToolbarRegion()
    var barRegion: NSView { region }
    private(set) var revealed = false
    private var modeNotice: NSView?
    private var noticeTimeout: Task<Void, Never>?
    private var topInset: CGFloat = 0
    private var pinned = false
    func setPinned(_ value: Bool) {
        pinned = value
        if value {
            trackPointer(at: CGPoint(x: bounds.midX, y: bounds.maxY), dragging: false)
            centerToolbar()
        } else { hide() }
    }

    init(frame: NSRect, bar: NSView) {
        self.bar = bar
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        bar.isHidden = true
        barRegion.wantsLayer = true
        barRegion.layer?.masksToBounds = true
        barRegion.isHidden = true
        addSubview(barRegion)
        barRegion.addSubview(bar)
        // A local app on another display may own focus when the pointer returns.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
        cancel()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    private var height: CGFloat { Self.barHeight + topInset }

    func covers(_ locationInWindow: NSPoint) -> Bool {
        region.containsControl(convert(locationInWindow, from: nil))
    }

    func resize(for screen: NSScreen) {
        // Keep the remote Mac's menu usable even with the controls open.
        resize(to: screen.frame.size, menuHeight: max(24, screen.safeAreaInsets.top, NSApp.mainMenu?.menuBarHeight ?? 0))
    }

    func resize(to size: CGSize, menuHeight: CGFloat) {
        topInset = menuHeight
        frame = CGRect(origin: .zero, size: size)
        cancel()
    }

    override func mouseEntered(with event: NSEvent) {
        (window as? DisplayWindow)?.stage?.resumeCapture(on: .entry)
    }

    override func mouseExited(with event: NSEvent) {
        hide()
        guard let display = window as? DisplayWindow else { return }
        let point = display.convertPoint(toScreen: event.locationInWindow)
        if !display.frame.contains(point), NSScreen.screens.contains(where: { $0.frame.contains(point) }) {
            display.stage?.pauseCapture(leavingScreen: true)
        }
    }

    func pointerDown(at point: NSPoint) {
        // A menu opens downward into the toolbar's area. Clear it immediately
        // so the remote menu receives the next click.
        if !region.containsControl(point) { cancel() }
    }

    func trackPointer(at point: NSPoint, dragging: Bool) {
        let depth = bounds.maxY - point.y
        guard point.x >= bounds.minX, point.x < bounds.maxX, depth >= 0, depth <= height else {
            hide()
            return
        }
        guard !revealed, depth <= Self.edge, !dragging else { return }
        revealed = true
        region.interactive = true
        barRegion.isHidden = false
        bar.isHidden = false
        // SwiftUI can defer intrinsic sizing until a hidden hosting view is visible.
        centerToolbar()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.revealed else { return }
            self.centerToolbar()
        }
        slide()
    }

    private func hide() {
        guard !pinned, revealed, (window as? DisplayWindow)?.stage?.session?.readout.toolbarBusy != true else { return }
        revealed = false
        region.interactive = false
        slide()
    }

    private func slide() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.animator().setFrameOrigin(NSPoint(x: 0, y: revealed ? 0 : Self.barHeight))
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.revealed else { return }
                self.bar.isHidden = true
                self.barRegion.isHidden = true
            }
        }
    }

    func showShortcutMode(_ title: String, failed: Bool) {
        let duration: Duration = failed ? .seconds(5) : .seconds(1.8)
        noticeTimeout?.cancel()
        modeNotice?.removeFromSuperview()
        let notice = ShortcutNotice(rootView: Text(title).font(.body.weight(.medium))
            .foregroundStyle(.white).padding(.horizontal, 18).padding(.vertical, 10)
            .background(.black.opacity(0.85), in: Capsule()))
        let size = notice.fittingSize
        notice.frame = NSRect(x: bounds.midX - size.width / 2, y: 42, width: size.width, height: size.height)
        notice.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        addSubview(notice)
        modeNotice = notice
        noticeTimeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.modeNotice?.removeFromSuperview()
            self?.modeNotice = nil
        }
    }

    @objc func cancel() {
        if pinned { centerToolbar(); return }
        guard (window as? DisplayWindow)?.stage?.session?.readout.toolbarBusy != true else { return }
        revealed = false
        region.interactive = false
        bar.isHidden = true
        barRegion.isHidden = true
        centerToolbar()
        bar.frame.origin = NSPoint(x: 0, y: Self.barHeight)
    }

    private var measuredWidth: CGFloat?

    // An NSHostingView can transiently report zero during a tooltip, a
    // popover or a root-view change. Keep the last actual measurement.
    func centerToolbar(measurement: CGFloat? = nil) {
        let preferred = measurement ?? bar.fittingSize.width
        if preferred.isFinite, preferred > 0 { measuredWidth = ceil(preferred) }
        let width = min(bounds.width, measuredWidth ?? bounds.width)
        barRegion.frame = NSRect(x: floor((bounds.width - width) / 2), y: bounds.height - height,
                                 width: width, height: Self.barHeight)
        bar.frame.size = barRegion.bounds.size
    }
}

@MainActor final class StageView: NSView {
    weak var session: Session?
    let desktop: DesktopView
    private var display: DisplayWindow?
    let capture = CaptureMode()
    private var keyboard = KeyboardCapture()
    private weak var trackedFrame: NSView?
    private var frameTracking: NSTrackingArea?
    private var toolbar: (Bool, CaptureMode.State) -> AnyView
    private var host: NSHostingView<AnyView>?
    private var titleBar: SessionTitleBar?
    private weak var greenButton: NSButton?
    private weak var originalTarget: AnyObject?
    private var originalAction: Selector?

    convenience init(toolbar: @escaping (Bool, CaptureMode.State) -> AnyView) {
        self.init(desktop: DesktopView(frame: .zero), toolbar: toolbar)
    }

    init(desktop: DesktopView, toolbar: @escaping (Bool, CaptureMode.State) -> AnyView) {
        self.desktop = desktop
        self.toolbar = toolbar
        super.init(frame: .zero)
        desktop.stage = self
        desktop.autoresizingMask = [.width, .height]
        addSubview(desktop)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited,
            .inVisibleRect, .enabledDuringMouseDrag], owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func updateToolbar(_ view: @escaping (Bool, CaptureMode.State) -> AnyView) {
        toolbar = view
        refreshToolbar()
    }

    func resizeAudioControls() { refreshToolbar() }

    func refreshToolbar() {
        guard let display else {
            titleBar?.update(view: toolbar(false, capture.state), video: desktop.fittingVideoSize)
            return
        }
        guard let host else { return }
        let width = display.frame.width
        let size: ControlSize = width < 740 ? .mini : width < 890 ? .small : .regular
        guard let surface = display.contentView as? OverlaySurface else { return }
        // Follow the fixed-size SwiftUI content, including optional audio controls.
        // The hosting frame itself is constrained by the AppKit slide animation.
        host.rootView = AnyView(toolbar(true, capture.state).controlSize(size)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { [weak surface] width in
                surface?.centerToolbar(measurement: width)
            })
        surface.centerToolbar()
    }

    // Track entry into the video and exit from the entire window. Moving
    // onto the title-bar keyboard button must not pause it before the click.
    override func mouseEntered(with event: NSEvent) {
        guard display == nil, event.trackingArea !== frameTracking else { return }
        resumeCapture(on: .entry)
    }

    override func mouseExited(with event: NSEvent) {
        handleWindowExit(from: event.trackingArea, at: event.locationInWindow)
    }

    func handleWindowExit(from area: NSTrackingArea?, at point: NSPoint) {
        guard display == nil, let window else { return }
        if let frameTracking {
            guard area === frameTracking else { return }
        } else if window.frame.contains(window.convertPoint(toScreen: point)) { return }
        pauseCapture(leavingScreen: true)
    }

    @objc private func pauseWindowCapture() {
        if display == nil { pauseCapture() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        restoreWindow()
        guard let window else { leave(); return }
        if session != nil { ViewerVisibility.shared.attach(self) }
        titleBar = SessionTitleBar(window: window, view: toolbar(false, capture.state))
        titleBar?.update(view: toolbar(false, capture.state), video: desktop.fittingVideoSize)
        if let button = window.standardWindowButton(.zoomButton) {
            greenButton = button
            originalTarget = button.target
            originalAction = button.action
            button.target = self
            button.action = #selector(toggleDisplay)
        }
        if let frame = window.contentView?.superview {
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited,
                .inVisibleRect, .enabledDuringMouseDrag], owner: self, userInfo: nil)
            frame.addTrackingArea(area)
            trackedFrame = frame
            frameTracking = area
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(pauseWindowCapture), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(pauseWindowCapture), name: NSWindow.didMiniaturizeNotification, object: window)
        center.addObserver(self, selector: #selector(pauseWindowCapture), name: NSApplication.willResignActiveNotification, object: NSApp)
        center.addObserver(self, selector: #selector(resizeTitleBar), name: NSWindow.didResizeNotification, object: window)
        center.addObserver(self, selector: #selector(fitWindow), name: NSWindow.didEndLiveResizeNotification, object: window)
        center.addObserver(self, selector: #selector(enterSpace), name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(leave), name: NSWindow.willExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(leave), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(fitScreen), name: NSWindow.didChangeScreenNotification, object: window)
        center.addObserver(self, selector: #selector(fitScreen), name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        if window.styleMask.contains(.fullScreen) {
            DispatchQueue.main.async { [weak self] in self?.enterSpace() }
        } else if session?.resumeFullScreen == true {
            session?.resumeFullScreen = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.isKeyWindow == true, self.session?.phase == .live else { return }
                self.enter()
            }
        }
    }

    @objc private func resizeTitleBar() {
        if display == nil { titleBar?.windowResized(view: toolbar(false, capture.state)) }
    }

    @objc private func fitWindow() {
        if display == nil { titleBar?.fitVideo() }
    }

    func restoreWindow() {
        ViewerVisibility.shared.detach(self)
        stopCapture(notify: false)
        if let area = frameTracking { trackedFrame?.removeTrackingArea(area) }
        frameTracking = nil
        trackedFrame = nil
        titleBar?.restore()
        titleBar = nil
        if let button = greenButton, button.target === self, button.action == #selector(toggleDisplay) {
            button.target = originalTarget
            button.action = originalAction
        }
        greenButton = nil
        originalTarget = nil
        originalAction = nil
    }

    @objc func toggleDisplay() {
        if window?.styleMask.contains(.fullScreen) == true {
            window?.toggleFullScreen(nil)
        } else if display != nil {
            endDisplay(restoringFocus: true)
        } else {
            NSApp.activate()
            enter()
        }
    }

    @objc private func enterSpace() {
        if window?.styleMask.contains(.fullScreen) == true { enter() }
    }

    private func enter() {
        guard display == nil, let window, let screen = window.screen else { return }
        stopCapture(notify: false)
        desktop.hideNotice()
        let child = DisplayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        child.stage = self
        child.collectionBehavior = window.styleMask.contains(.fullScreen) ? [.fullScreenAuxiliary] : [.fullScreenNone]
        child.isReleasedWhenClosed = false
        child.animationBehavior = .none
        child.acceptsMouseMovedEvents = true
        child.title = window.title
        let controls = NSHostingView(rootView: toolbar(true, .off))
        controls.sizingOptions = [.intrinsicContentSize]
        host = controls
        let surface = OverlaySurface(frame: screen.frame, bar: controls)
        surface.setPinned(session?.readout.pinToolbar == true)
        child.contentView = surface
        display = child
        window.addChildWindow(child, ordered: .above)
        desktop.removeFromSuperview()
        surface.addSubview(desktop, positioned: .below, relativeTo: surface.barRegion)
        fitScreen()
        NotificationCenter.default.addObserver(surface, selector: #selector(OverlaySurface.cancel),
                                               name: NSWindow.didResignKeyNotification, object: child)
        NotificationCenter.default.addObserver(child, selector: #selector(DisplayWindow.updatePresentation),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(child, selector: #selector(DisplayWindow.restorePresentation),
                                               name: NSApplication.willResignActiveNotification, object: NSApp)
        child.makeKeyAndOrderFront(nil)
        child.makeFirstResponder(desktop)
    }

    @objc private func fitScreen() {
        guard let display else { session?.virtualWindowMoved(); return }
        guard let screen = window?.screen, let surface = display.contentView as? OverlaySurface else { return }
        display.setFrame(screen.frame, display: true)
        surface.resize(for: screen)
        refreshToolbar()
        desktop.frame = surface.bounds
        session?.matchFullScreen(screen)
    }

    // Teardown and native Space transitions must not activate a closing viewer.
    @objc func leave() { endDisplay(restoringFocus: false) }

    private func endDisplay(restoringFocus: Bool) {
        stopCapture(notify: false)
        guard let child = display else { return }
        display = nil
        session?.matchFullScreen(nil)
        child.stage = nil
        NotificationCenter.default.removeObserver(child, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.removeObserver(child, name: NSApplication.willResignActiveNotification, object: NSApp)
        (child.contentView as? OverlaySurface)?.cancel()
        host = nil
        returnDesktop(from: child, restoringFocus: restoringFocus)
    }

    func returnDesktop(from child: DisplayWindow, restoringFocus: Bool) {
        // Transfer key-window ownership before closing the full-screen window.
        // Otherwise AppKit can select the previously active app during close.
        let viewer = window
        // Fit the regular window behind the full-screen overlay so it never
        // flashes the old aspect ratio after the first virtual display match.
        if session?.displayKind == .virtual, session?.readout.isAdditional == true {
            titleBar?.update(view: toolbar(false, capture.state), video: desktop.fittingVideoSize)
            titleBar?.fitVideo()
        }
        desktop.removeFromSuperview()
        child.parent?.removeChildWindow(child)
        desktop.frame = bounds
        addSubview(desktop)
        viewer?.makeFirstResponder(desktop)
        if restoringFocus { viewer?.makeKeyAndOrderFront(nil) }
        child.restorePresentation()
        child.close()
        titleBar?.update(view: toolbar(false, capture.state), video: desktop.fittingVideoSize)

        guard restoringFocus, let viewer, viewer.isVisible else { return }
        if !NSApp.isActive { NSApp.activate() }
        // Finish after the toolbar's mouse-up and presentation changes. Respect
        // a subsequent app switch, new full-screen session, or disconnect.
        DispatchQueue.main.async { [weak self, weak viewer] in
            guard let self, let viewer, self.window === viewer, self.display == nil, self.session?.phase == .live,
                  self.desktop.window === viewer, viewer.isVisible, !viewer.isMiniaturized,
                  NSApp.isActive, NSApp.keyWindow == nil || NSApp.keyWindow === viewer,
                  viewer.attachedSheet == nil else { return }
            viewer.makeKeyAndOrderFront(nil)
            viewer.makeFirstResponder(self.desktop)
        }
    }
}

// One capture owner travels with the desktop. The regular window and its
// borderless child never install competing keyboard or gesture filters.
extension StageView {
    var capturesShortcuts: Bool { capture.state == .active }

    private var inputWindow: NSWindow? {
        guard !ViewerVisibility.shared.switching, !NSApp.isHidden,
              let window, let panel = desktop.window,
              panel.isVisible, !panel.isMiniaturized, panel.attachedSheet == nil else { return nil }
        if let display {
            guard panel === display, display.parent === window else { return nil }
        } else if panel !== window || desktop.superview !== self { return nil }
        return panel
    }

    var canCapture: Bool {
        guard let panel = inputWindow else { return false }
        return NSApp.isActive && panel.isKeyWindow && panel.firstResponder === desktop && desktop.captureReady &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    func toggleShortcuts() {
        if capture.state != .off { stopCapture(); return }
        guard let panel = inputWindow, panel.isKeyWindow, desktop.inputReady else { return }
        desktop.releaseKeys()
        panel.makeFirstResponder(desktop)
        startCapture(manual: true)
    }

    private var pointerOverViewer: Bool {
        guard let panel = inputWindow, desktop.inputReady, NSEvent.pressedMouseButtons == 0,
              session?.readout.toolbarBusy != true else { return false }
        let point = NSEvent.mouseLocation
        let local = panel.convertPoint(fromScreen: point)
        return desktop.bounds.contains(desktop.convert(local, from: nil)) &&
            (panel.contentView as? OverlaySurface)?.covers(local) != true &&
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }

    enum ResumeTrigger { case entry, click }

    func resumeCapture(on trigger: ResumeTrigger) {
        guard capture.state == .paused, desktop.inputReady, let panel = inputWindow else { return }
        if trigger == .entry && session?.options.resumeCapture == false { return }
        capture.resume(while: { [weak self, weak panel] in
            guard let self, let panel, inputWindow === panel else { return false }
            return trigger == .click || pointerOverViewer
        }, focus: {
            if trigger == .entry {
                if !NSApp.isActive { NSApp.activate() }
                if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            }
            panel.makeFirstResponder(desktop)
        }, when: { [weak self] in self?.canCapture == true && self?.desktop.inputReady == true }) { [weak self] in
            self?.startCapture(manual: false)
        }
    }

    private func showCapture(_ captured: Bool, failure: KeyboardCapture.Failure? = nil, paused: Bool = false) {
        let limited = keyboard.sessionOnly
        let gestures = keyboard.capturingGestures
        var enabled = limited ? "Limited capture · Raycast may keep shortcuts" : "Remote shortcuts on"
        if gestures { enabled += " · Swipes on" }
        else if SpaceGestureCapture.enabled { enabled += " · Swipes unavailable" }
        let auto = session?.options.resumeCapture != false
        let resume = auto ? "Move the pointer back to resume" : "Click the viewer to resume"
        let disabled = paused ? "Remote shortcuts off  ·  " + resume : "Remote shortcuts off"
        let title = failure?.rawValue ?? (captured ? "\(enabled)  ·  \(Keyboard.captureShortcut) to release" : disabled)
        if let surface = display?.contentView as? OverlaySurface {
            surface.showShortcutMode(title, failed: failure != nil)
        } else {
            desktop.showNotice(title)
        }
    }

    private func startCapture(manual: Bool) {
        do {
            try keyboard.start(in: self, promptForPermission: manual)
            capture.started()
            refreshToolbar()
            showCapture(true)
        } catch {
            capture.stop()
            refreshToolbar()
            showCapture(false, failure: error as? KeyboardCapture.Failure ?? .unavailable)
        }
    }

    func prepareDisplaySwitch() {
        if capturesShortcuts { keyboard.resetHeldInput() }
    }

    // Only an explicit numbered selection in this display group can pass a
    // live filter to another window. Ordinary focus changes still pause it.
    func focusDisplay(from source: StageView?) {
        guard let panel = desktop.window else { return }
        let transfer = source.flatMap { previous -> KeyboardCapture? in
            guard previous !== self, previous.capturesShortcuts, previous.canCapture,
                  !capturesShortcuts, desktop.inputReady else { return nil }
            previous.capture.pause()
            previous.desktop.releaseInput()
            previous.refreshToolbar()
            let active = previous.keyboard
            previous.keyboard = KeyboardCapture()
            return active
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(desktop)
        guard let transfer else { return }
        guard canCapture, desktop.inputReady, !capturesShortcuts else {
            transfer.stop()
            return
        }
        desktop.releaseInput()
        keyboard = transfer
        keyboard.transfer(to: self)
        capture.started()
        refreshToolbar()
    }

    func pauseCapture(leavingScreen: Bool = false) {
        let wasActive = capturesShortcuts
        capture.pause()
        guard wasActive else { return }
        keyboard.stop()
        if leavingScreen && desktop.crossing { desktop.releaseKeys() }
        else { desktop.releaseInput() }
        refreshToolbar()
        showCapture(false, paused: true)
    }

    func stopCapture(_ failure: KeyboardCapture.Failure? = nil, notify: Bool = true) {
        guard capture.state != .off else { return }
        capture.stop()
        keyboard.stop()
        desktop.releaseKeys()
        refreshToolbar()
        if notify { showCapture(false, failure: failure) }
    }
}
