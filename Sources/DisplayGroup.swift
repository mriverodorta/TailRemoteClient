import TailRoveCore
import SwiftUI

enum DisplayLayout: String, CaseIterable, Codable {
    case single = "Single"
    case combined = "Combined"
    case windows = "Separate Windows"
}

// Rectangles use top-left coordinates, like the host and DesktopView. Keep
// display identity separate from resolution, including for identical panels.
struct DisplayCanvas {
    let size: CGSize
    let frames: [String: CGRect]

    init(_ screens: [Host.Display], origins: [String: CGPoint], saved: [String: CGPoint]) {
        let live = screens.allSatisfy { origins[$0.id] != nil }
        let sample = CGSize(width: 328, height: 132)
        let map = DisplayMap.frames(screens, in: sample, origins: [:], saved: saved)
        let width = screens.reduce(CGFloat.zero) { $0 + $1.logicalSize.width }
        let height = screens.map { $0.logicalSize.height }.max() ?? 1
        let scale = max(width / sample.width, 2 * height / sample.height)
        var boxes = [String: CGRect]()
        var edge: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let extent = screen.logicalSize
            var rect = CGRect(origin: CGPoint(x: edge, y: -extent.height / 2), size: extent)
            if live, let origin = origins[screen.id] {
                rect.origin = origin
            } else if !saved.isEmpty {
                rect.origin = CGPoint(x: map[index].midX * scale - extent.width / 2,
                                      y: map[index].midY * scale - extent.height / 2)
            }
            // Never stack desktops on top of each other, even for mirrored
            // coordinates or an overlapping user diagram.
            if boxes.values.contains(where: { $0.intersects(rect.insetBy(dx: 0.5, dy: 0.5)) }) {
                rect.origin.x = boxes.values.map(\.maxX).max() ?? 0
            }
            boxes[screen.id] = rect
            edge += extent.width
        }
        let bounds = boxes.values.reduce(CGRect.null) { $0.union($1) }
        size = bounds.isNull ? .zero : bounds.size
        frames = boxes.mapValues { $0.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
    }

    func frame(_ id: String, in bounds: CGRect) -> CGRect {
        guard let rect = frames[id], size.width > 0 else { return .zero }
        let fit = Geometry.fit(size, in: bounds)
        let factor = fit.width / size.width
        return CGRect(x: fit.minX + rect.minX * factor, y: fit.minY + rect.minY * factor,
                      width: rect.width * factor, height: rect.height * factor)
    }
}

// Resolve the local destination once when the user requests the extension.
// Prefer an unused external monitor over the laptop panel in a docked setup.
@MainActor struct ExtensionTarget {
    let screen: NSScreen
    let mode: ScreenMode
    let choice: VirtualResolution
    let followWindow: Bool

    static func preferredIndex(builtIn: [Bool], current: Int) -> Int {
        builtIn.indices.first { $0 != current && !builtIn[$0] }
            ?? builtIn.indices.first { $0 != current } ?? current
    }

    static func preferred(for window: NSWindow?, saved: DeskSeat? = nil, rows: [Host.Display] = [],
                          choice: VirtualResolution = .local, restoring settings: DisplaySettings? = nil) -> ExtensionTarget? {
        let screens = NSScreen.screens
        guard let current = window?.screen ?? NSScreen.main, let index = screens.firstIndex(of: current) else { return nil }
        let builtIn = screens.map { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(id.uint32Value) != 0
        }
        let remembered = saved?.screen
        let screen = remembered ?? screens[preferredIndex(builtIn: builtIn, current: index)]
        let local = try? ScreenMode(size: screen.frame.size, scale: screen.backingScaleFactor)
        let match = settings?.startupMatch(local: local, destinationAvailable: remembered != nil || screens.count > 1)
        guard let mode = match ?? choice.resolve(rows, local: local) else { return nil }
        return ExtensionTarget(screen: screen, mode: mode, choice: choice, followWindow: match != nil)
    }
}

@MainActor final class DisplayGroup {
    weak var owner: Session?
    let anchor: String
    let extensionTarget: ExtensionTarget?
    var streamLimit: Int? {
        guard let owner else { return nil }
        return Self.videoLimit(for: screens, settings: owner.options.screens, includeVirtual: extensionTarget != nil)
    }

    // A pair of full Retina desktops can exceed the host encoder throughput.
    // Limit the video offer only, never the remote desktop or input coordinates.
    static func videoLimit(for rows: [Host.Display], settings: DisplaySettings, includeVirtual: Bool = false) -> Int? {
        let streams = rows.filter { includeVirtual || $0.kind == .physical }
        guard settings.nativeStreams != true, streams.count >= 2 else { return nil }
        let pixels = streams.reduce(0.0) { total, row in
            total + Double(max(0, row.pixelWidth ?? 0)) * Double(max(0, row.pixelHeight ?? 0))
        }
        guard pixels > 8_000_000 else { return nil }
        // Keep a comparable total pixel budget as the screen count rises.
        return max(1280, Int(1152 * sqrt(2 / Double(streams.count))) * 2)
    }

    private var layout: DisplayLayout
    private var startup: Task<Void, Never>?
    private var screens = [Host.Display]()
    private var panes = [DisplayPane]()
    var virtualSession: Session? {
        guard open, presented, extensionTarget != nil, recovering.isEmpty,
              panes.count == 1, let pane = panes.first, pane.id == "virtual",
              pane.session.phase == .live, pane.session.streamID != nil else { return nil }
        return pane.session
    }
    private var pendingClose = [Task<Void, Never>]()
    private var open = true
    private var presented = false
    private var dragCheck: Task<Void, Never>?
    private var signaling: Signaling?
    private var retrying = [String: Task<Void, Never>]()
    private var recovering = Set<String>()
    private var reduced = Set<String>()
    private var adjusting: Task<Void, Never>?
    private var quality = [String: StreamQuality]()
    private var lastChange = ContinuousClock.now

    func destination(_ id: String) -> NSScreen? {
        if layout == .windows {
            if id == "virtual", let extensionTarget { return extensionTarget.screen }
            return owner?.options.screens.seats?[id]?.screen
        }
        return owner?.surface?.window?.screen
    }

    func limit(for id: String) -> Int? {
        if reduced.contains(id) { return min(1600, streamLimit ?? 1600) }
        if owner?.options.screens.adaptive == true && owner?.options.screens.detailDisplay == id { return nil }
        return streamLimit
    }

    func evaluateQuality() {
        guard adjusting == nil, presented, open, let owner, !owner.readout.preparing, owner.options.screens.adaptive == true,
              owner.options.screens.nativeStreams != true, recovering.isEmpty,
              let root = owner.surface, !root.busy, !owner.readout.inputBlocked,
              !owner.playback.settings.grab, !owner.playback.checking,
              panes.allSatisfy({ !$0.desktop.busy && !$0.session.readout.inputBlocked }) else {
            quality.removeAll()
            return
        }
        // Count each child's measurements once. A hidden or slow sibling
        // cannot cause a different monitor to lose detail.
        guard let pane = panes.first(where: { pane in
            guard pane.desktop.visibleForPlayback, !NSApp.isHidden,
                  owner.options.screens.detailDisplay != pane.id,
                  reduced.contains(pane.id) || max(pane.session.dimensions.width, pane.session.dimensions.height) > 1600
            else { quality[pane.id] = nil; return false }
            return quality[pane.id, default: StreamQuality()].change(
                [pane.session.readout.value], reduced: reduced.contains(pane.id))
        }), ContinuousClock.now - lastChange >= .seconds(45) else { return }
        let low = reduced.contains(pane.id)
        lastChange = .now
        quality[pane.id] = nil
        if low { reduced.remove(pane.id) } else { reduced.insert(pane.id) }
        let limit = limit(for: pane.id)
        let stream = pane.session.streamID
        adjusting = Task { [weak self, weak pane] in
            guard let self, let pane else { return }
            defer { adjusting = nil }
            let applied = await pane.session.applyCaptureLimit(limit)
            guard applied != .applied, open, !Task.isCancelled, panes.contains(where: { $0 === pane }),
                  pane.session.streamID == stream, !recovering.contains(pane.id) else { return }
            // A legacy reconnect can lose a held button or audio lease. Check
            // again because input may have started while awaiting the reply.
            guard applied == .unsupported, !owner.readout.preparing, !owner.playback.settings.grab, !owner.playback.checking,
                  owner.surface?.busy == false, !pane.desktop.busy, !pane.session.readout.inputBlocked else {
                if low { reduced.insert(pane.id) } else { reduced.remove(pane.id) }
                return
            }
            restart(pane, qualityChange: true)
        }
    }

    func recover(_ session: Session) {
        guard open, let pane = panes.first(where: { $0.session === session }) else { return }
        restart(pane, qualityChange: false)
    }

    private func restart(_ pane: DisplayPane, qualityChange: Bool) {
        guard let owner, let signaling, let expected = screens.first(where: { $0.id == pane.id }) else { return }
        let id = pane.id
        if !qualityChange {
            owner.playback.ownershipInterrupted()
            if let last = pane.lastFailure, ContinuousClock.now - last < .seconds(45) {
                remove(pane, failed: true)
                owner.surface?.showNotice("Additional display unavailable. Select it again to retry.")
                return
            }
            pane.lastFailure = .now
        }
        recovering.insert(id)
        dragCheck?.cancel()
        owner.playback.setMultiple(true)
        for view in panes.map(\.desktop) { view.canCrossDisplays = false }
        owner.surface?.canCrossDisplays = false
        pane.desktop.suspendInput()
        pane.session.disconnect()
        owner.surface?.showNotice(qualityChange ? "Adjusting secondary video detail…" : "Reconnecting \(expected.title)…")
        let cleanup = pane.session.cleanup
        retrying[id] = Task { [weak self, weak pane] in
            await cleanup?.value
            guard let self, let pane else { return }
            defer { retrying[id] = nil }
            for delay in [250, 1000, 2000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard open, !Task.isCancelled, let owner = self.owner, let primary = owner.streamID else { return }
                guard let status = try? await signaling.status(timeout: 2) else { continue }
                guard open, !Task.isCancelled, panes.contains(where: { $0 === pane }) else { return }
                guard status.displays.contains(where: { $0.id == id && $0.kind == expected.kind }) else { break }
                let known = Set([primary] + panes.compactMap { $0.session.streamID })
                guard let sessions = status.sessions, sessions.contains(where: { $0.id == primary }),
                      sessions.allSatisfy({ known.contains($0.id) }) else { continue }
                pane.session.openLinked(self, display: id, owner: owner, api: signaling)
                return
            }
            if open && !Task.isCancelled { remove(pane, failed: true) }
        }
    }

    func rememberDesk() {
        guard presented, let owner else { return }
        var seats: [String: DeskSeat]?
        if layout == .windows {
            var found = [String: DeskSeat]()
            found[anchor] = DeskSeat.capture(owner.surface?.window)
            for pane in panes { found[pane.id] = DeskSeat.capture(pane.desktop.window) }
            if found.count == panes.count + 1 { seats = found }
        }
        owner.rememberLayout(layout, extended: extensionTarget != nil,
                             ids: screens.filter { $0.kind == .physical }.map(\.id), seats: seats)
    }

    private func restoreSeats(_ owner: Session, _ desktop: DesktopView) -> Bool {
        guard owner.options.screens.rememberLayout != false, let seats = owner.options.screens.seats else { return false }
        let views = [(anchor, desktop)] + panes.map { ($0.id, $0.desktop) }
        var assignments = [(DesktopView, NSScreen, CGRect, Bool)]()
        for (id, view) in views {
            guard let seat = seats[id], let screen = seat.screen, let panel = view.window,
                  let frame = seat.frame(in: screen.visibleFrame, minimum: CGSize(width: SessionTitleBar.minimumWidth, height: 230))
            else { return false }
            if panel is DisplayWindow && (panel.screen != screen || !seat.fullScreen) { return false }
            assignments.append((view, screen, frame, seat.fullScreen))
        }
        for (view, screen, frame, full) in assignments where !(view.window is DisplayWindow) {
            view.window?.setFrame(frame, display: true)
            if full && assignments.filter({ $0.1 == screen }).count == 1 && view.window?.screen == screen {
                view.stage?.toggleDisplay()
            }
        }
        return true
    }

    private func checkDragging() {
        dragCheck?.cancel()
        guard let owner, let root = owner.surface else { return }
        let views = [root] + panes.map(\.desktop)
        for view in views { view.canCrossDisplays = false }
        let ids = ([owner] + panes.map(\.session)).compactMap(\.streamID)
        owner.playback.setMultiple(true, sessions: ids.count == views.count ? ids : [])
        guard ids.count == views.count, let peer = owner.target?.tail else { return }
        for view in views {
            view.dragPeers = { [weak self] in
                guard let self, open, let root = self.owner?.surface else { return [] }
                return [root] + panes.map(\.desktop)
            }
        }
        dragCheck = Task { [weak self] in
            var link: AudioLink?
            while !Task.isCancelled {
                if link == nil { link = try? await AudioLink.make(peer: peer, listening: false) }
                let available = await link?.enableDragging(ids) == true
                if !available { link = nil }
                guard !Task.isCancelled, self?.open == true else { return }
                for view in views { view.canCrossDisplays = available }
                do { try await Task.sleep(for: .seconds(available ? 2 : 8)) } catch { return }
            }
        }
    }

    init(owner: Session, anchor: String, layout: DisplayLayout, extensionTarget: ExtensionTarget? = nil) {
        self.extensionTarget = extensionTarget
        self.owner = owner
        self.anchor = anchor
        self.layout = layout
    }

    static func anchor(in rows: [Host.Display], active: String?) -> String? {
        let physical = rows.filter { $0.kind == .physical }
        guard physical.count > 1, Set(physical.map(\.id)).count == physical.count else { return nil }
        return (physical.first { $0.id == active } ?? physical.first { $0.primary == true } ?? physical.first)?.id
    }

    func start(api: Signaling, primary: String, matcher: DisplayMatcher, primaryLimit: Int? = nil) {
        signaling = api
        startup = Task { [weak self] in
            await matcher.waitForChanges()
            guard let self, open, let owner else { return }
            do {
                guard owner.readout.activeDisplay == anchor, matcher.manual == anchor, !matcher.deferred else {
                    throw ViewerError("Couldn’t prepare the original display.")
                }
                if owner.readout.captureEdge != primaryLimit || owner.sizeUncertain {
                    var applied = await owner.applyCaptureLimit(primaryLimit)
                    guard open, owner.group === self, primary == owner.streamID else { return }
                    if applied == .delayed {
                        try await Task.sleep(for: .seconds(2))
                        guard open, owner.group === self, primary == owner.streamID, owner.readout.activeDisplay == anchor else { return }
                        applied = await owner.applyCaptureLimit(primaryLimit)
                        guard open, owner.group === self, primary == owner.streamID else { return }
                    }
                    if applied == .unsupported, extensionTarget == nil, let target = owner.target {
                        owner.connect(target, tailscaleOnly: owner.secureOnly,
                                      start: Session.DisplayStart(display: anchor, layout: layout, limit: primaryLimit))
                        return
                    }
                }
                guard open else { return }
                owner.playback.setMultiple(true)
                var arrangement: Task<Void, Never>?
                matcher.prepareArrangement = { [weak owner] in
                    arrangement = Task { await owner?.readout.refreshArrangement?() }
                }
                defer { matcher.prepareArrangement = nil; arrangement?.cancel() }
                if let extensionTarget {
                    let creating = !owner.readout.displays.contains { $0.kind == .virtual }
                    let rows = try await matcher.extend(extensionTarget.mode, anchor: anchor, followWindow: extensionTarget.followWindow)
                    guard open else { return }
                    if creating && matcher.createdVirtual { owner.rememberResolution(extensionTarget.choice) }
                    screens = rows.sorted { $0.kind == .physical && $1.kind == .virtual }
                    owner.readout.displays = screens
                } else {
                    let host = try await api.status(timeout: 4)
                    guard open else { return }
                    guard host.sessions?.count == 1, host.sessions?.first?.id == primary,
                          Self.anchor(in: host.displays, active: anchor) == anchor else {
                        throw ViewerError("Check the remote displays and close other sessions before trying again.")
                    }
                    screens = host.displays.filter { $0.kind == .physical }
                    owner.readout.displays = host.displays
                    matcher.prepareArrangement?()
                }
                await arrangement?.value
                guard open else { return }
                panes = screens.filter { $0.id != self.anchor }.map { DisplayPane(id: $0.id) }
                for pane in panes {
                    pane.session.openLinked(self, display: pane.id, owner: owner, api: api)
                }
            } catch {
                failed((error as? ViewerError)?.message ?? "Couldn’t open the remote displays. Try again.")
            }
        }
    }

    func ready(_ session: Session) {
        guard open, let owner, let pane = panes.first(where: { $0.session === session }) else { return }
        recovering.remove(pane.id)
        pane.attach()
        if presented {
            session.readout.layout = layout
            pane.desktop.needsLayout = true
            pane.desktop.stage?.resizeAudioControls()
        }
        let readout = session.readout
        readout.displays = owner.readout.displays
        readout.manual = pane.id
        readout.screenSettings = owner.readout.screenSettings
        readout.arrangement = owner.readout.arrangement
        readout.chooseDisplay = { [weak self] id in self?.owner?.readout.chooseDisplay?(id) }
        if extensionTarget != nil {
            readout.manageVirtual = owner.readout.manageVirtual
            readout.extensionTarget = owner.readout.extensionTarget
            readout.canManageVirtual = owner.readout.canManageVirtual
            readout.createdVirtual = owner.readout.createdVirtual
        }
        let id = pane.id
        readout.selectLayout = { [weak self] mode in
            guard let self else { return }
            if mode == .single { self.owner?.stopGroup(then: id, select: true) }
            else { self.owner?.showDisplays(mode) }
        }
        guard panes.allSatisfy({ $0.session.phase == .live }) else { return }
        owner.readout.children = panes.map { $0.session.readout }
        presented = true
        present(layout)
        checkDragging()
    }

    func present(_ next: DisplayLayout) {
        guard open, let owner, let desktop = owner.surface, next != .single else { return }
        if presented && layout == .windows && layout != next { rememberDesk() }
        layout = next
        guard presented, owner.readout.layout != next else { return }
        desktop.releaseInput()
        owner.readout.streamCount = panes.count + 1
        owner.readout.layout = layout
        owner.readout.preparing = false
        desktop.clearCanvas()
        for pane in panes {
            pane.session.readout.layout = layout
            if layout == .combined { pane.hideWindow() }
        }
        if layout == .windows {
            // A borderless viewer would cover a new window on the same screen.
            if NSScreen.screens.count == 1 { desktop.stage?.leave() }
            for (index, pane) in panes.enumerated() {
                pane.showWindow(group: self, owner: owner, index: index)
            }
            if !restoreSeats(owner, desktop) { tileWindows() }
        } else {
            restoreFrame()
            arrange()
            desktop.window?.makeKeyAndOrderFront(nil)
            desktop.window?.makeFirstResponder(desktop)
        }
        rememberDesk()
        desktop.stage?.resizeAudioControls()
    }

    private var oldFrame: (original: CGRect, tiled: CGRect)?

    // First use spare local displays. When several windows share one screen,
    // make them visible side by side instead of cascading them over each other.
    static func grid(_ count: Int, in area: CGRect) -> [CGRect] {
        guard count > 1 else { return [] }
        let gap: CGFloat = 10
        let columns = min(Int((area.width + gap) / (SessionTitleBar.minimumWidth + gap)),
                          Int(ceil(sqrt(Double(count)))))
        guard columns > 0 else { return [] }
        let rows = (count + columns - 1) / columns
        let w = floor((area.width + gap) / CGFloat(columns)) - gap
        let h = floor((area.height + gap) / CGFloat(rows)) - gap
        guard h >= 230 else { return [] }
        return (0..<count).map { index in
            CGRect(x: area.minX + CGFloat(index % columns) * (w + gap),
                   y: area.maxY - h - CGFloat(index / columns) * (h + gap), width: w, height: h)
        }
    }

    private func tileWindows() {
        guard let desktop = owner?.surface, let window = desktop.window,
              !(window is DisplayWindow), let screen = window.screen else { return }
        let views = [desktop] + panes.map(\.desktop).filter { $0.window?.screen == screen }
        let cells = Self.grid(views.count, in: screen.visibleFrame.insetBy(dx: 8, dy: 8))
        guard cells.count == views.count else { return }
        let original = window.frame
        for (view, cell) in zip(views, cells) {
            guard let panel = view.window else { continue }
            let chrome = panel.frame.height - panel.contentLayoutRect.height
            let content = Geometry.fit(view.videoSize, in: CGRect(x: 0, y: 0, width: cell.width, height: cell.height - chrome))
            let width = max(SessionTitleBar.minimumWidth, floor(content.width))
            let height = ceil(content.height + chrome)
            panel.setFrame(CGRect(x: floor(cell.midX - width / 2), y: floor(cell.midY - height / 2),
                                  width: width, height: height), display: true)
        }
        oldFrame = (original, window.frame)
    }

    private func restoreFrame() {
        defer { oldFrame = nil }
        guard let oldFrame, let window = owner?.surface?.stage?.window,
              window.frame == oldFrame.tiled,
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(oldFrame.original) }) else { return }
        window.setFrame(oldFrame.original, display: true)
    }

    func arrange() {
        guard open, presented, layout == .combined, let owner else { return }
        let canvas = DisplayCanvas(screens, origins: owner.readout.arrangement, saved: owner.options.screens.positions)
        owner.surface?.setCanvas(canvas, primary: anchor, others: panes.map { ($0.id, $0.desktop) })
    }

    func resize(_ session: Session) {
        guard let pane = panes.first(where: { $0.session === session }) else { return }
        pane.desktop.videoSize = session.dimensions
        pane.desktop.needsLayout = true
        pane.desktop.stage?.resizeAudioControls()
    }

    func bandwidth(primary: Double?) -> Double? {
        let values = panes.compactMap { $0.session.readout.value.mbps }
        guard let primary, values.count == panes.count else { return nil }
        return values.reduce(primary, +)
    }

    func setMode(_ mode: PlaybackMode) {
        for pane in panes where !pane.session.readout.remembered { pane.session.setLinkedMode(mode) }
    }

    func checkTopology(_ rows: [Host.Display]) {
        guard open, !screens.isEmpty else { return }
        guard rows.contains(where: { $0.id == anchor && $0.kind == .physical }) else {
            failed("The main display disconnected. Returned to one screen.")
            return
        }
        for pane in panes {
            pane.session.readout.displays = rows
            if !rows.contains(where: { $0.id == pane.id && $0.kind == pane.session.displayKind }) {
                remove(pane, failed: true)
                guard open else { return }
            }
        }
        let updated = screens.compactMap { old in rows.first { $0.id == old.id } }
        if updated.map(\.logicalSize) != screens.map(\.logicalSize) {
            screens = updated
            arrange()
        }
        for pane in panes {
            pane.session.readout.displays = rows
            if let owner { pane.session.readout.screenSettings = owner.readout.screenSettings }
        }
    }

    func focusWindow(_ id: String) -> Bool {
        guard open, presented, layout == .windows else { return false }
        let desktop = id == anchor ? owner?.surface : panes.first { $0.id == id }?.desktop
        guard let desktop, desktop.window != nil, let target = desktop.stage else { return false }
        let viewers = [owner?.surface?.stage] + panes.map { $0.desktop.stage }
        let source = viewers.compactMap { $0 }.first { $0.capturesShortcuts && $0.canCapture }
        target.focusDisplay(from: source)
        return true
    }

    func remove(_ pane: DisplayPane, failed: Bool = false) {
        guard open, let index = panes.firstIndex(where: { $0 === pane }) else { return }
        if failed { owner?.playback.ownershipInterrupted() }
        if panes.count == 1 { owner?.stopGroup(failed: failed); return }
        retrying[pane.id]?.cancel()
        recovering.remove(pane.id)
        panes.remove(at: index)
        owner?.readout.streamCount = panes.count + 1
        screens.removeAll { $0.id == pane.id }
        if let task = pane.close() { pendingClose.append(task) }
        owner?.readout.children = panes.map { $0.session.readout }
        if !presented, panes.allSatisfy({ $0.session.phase == .live }) { presented = true; present(layout) }
        if !failed { rememberDesk() }
        arrange()
        checkDragging()
    }

    func failed(_ message: String) {
        guard open else { return }
        owner?.playback.ownershipInterrupted()
        owner?.stopGroup(failed: true)
        owner?.surface?.showNotice(message)
    }

    func close() -> [Task<Void, Never>] {
        open = false
        adjusting?.cancel()
        for retry in retrying.values { retry.cancel() }
        dragCheck?.cancel()
        owner?.surface?.dragPeers = nil
        owner?.surface?.canCrossDisplays = false
        // Cancelling a POST can leave a saved virtual screen behind. Drain it
        // before cleanup, even when the window closes during negotiation.
        if let startup { pendingClose.append(startup) }
        restoreFrame()
        owner?.surface?.clearCanvas()
        for pane in panes {
            if let task = pane.close() { pendingClose.append(task) }
        }
        panes = []
        return pendingClose
    }
}

// The same native renderer travels between a passive tile and a window.
// Reparenting a display never renegotiates video or starts another audio track.
@MainActor final class DisplayPane: NSObject, NSWindowDelegate {
    let id: String
    let session = Session()
    var lastFailure: ContinuousClock.Instant?
    let desktop = DesktopView(frame: .zero)
    private var window: NSWindow?
    private weak var group: DisplayGroup?

    init(id: String) { self.id = id }

    func attach() {
        session.surface = desktop
        desktop.videoSize = session.dimensions
        desktop.tileSession = session
        desktop.attach(session.receiver)
    }

    func showWindow(group: DisplayGroup, owner: Session, index: Int) {
        guard window == nil else { return }
        self.group = group
        let title = owner.target?.name ?? "Remote Desktop"
        let child = session
        let audio = owner.playback
        let stage = StageView(desktop: desktop) { [weak self] fullScreen, capture in
            AnyView(SessionToolbar(name: title, dimensions: child.dimensions, kind: child.displayKind,
                fullScreen: fullScreen, capture: capture,
                route: child.isLAN ? .lan : .tailscale, readout: child.readout, playback: audio,
                shortcuts: { child.surface?.stage?.toggleShortcuts() },
                toggle: { child.surface?.stage?.toggleDisplay() },
                disconnect: { [weak self] in self?.window?.performClose(nil) }))
        }
        stage.session = child
        let primary = owner.surface?.window?.screen
        var other = NSScreen.screens.filter { $0 != primary }
        if let target = group.extensionTarget?.screen, let position = other.firstIndex(of: target) {
            other.swapAt(0, position)
        }
        let screen = index < other.count ? other[index] : owner.surface?.window?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1000, height: 700)
        let width = max(SessionTitleBar.minimumWidth, min(900, area.width * 0.65))
        let offset = CGFloat(index) * 24
        let origin = owner.surface?.window?.frame
        let x = index < other.count ? area.midX - width / 2 : (origin?.minX ?? area.minX) + 50 + offset
        let y = index < other.count ? area.midY + 250 : (origin?.maxY ?? area.maxY) - 48 - offset
        let frame = NSRect(x: min(area.maxX - width, max(area.minX, x)),
                           y: max(area.minY, min(area.maxY, y) - 500), width: width, height: 470)
        // AppKit constrains a new window to the main screen unless we pass
        // the destination explicitly. Its initializer takes screen-local points.
        let local = frame.offsetBy(dx: -(screen?.frame.minX ?? 0), dy: -(screen?.frame.minY ?? 0))
        let panel = NSWindow(contentRect: local, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false, screen: screen)
        panel.setFrameOrigin(frame.origin)
        panel.isReleasedWhenClosed = false
        panel.title = title + " · " + (child.readout.displays.first { $0.id == id }?.title ?? "Display")
        panel.backgroundColor = .black
        panel.contentMinSize = NSSize(width: SessionTitleBar.minimumWidth, height: 180)
        panel.acceptsMouseMovedEvents = true
        panel.tabbingMode = .disallowed
        panel.delegate = self
        window = panel
        panel.contentView = stage
        desktop.frame = stage.bounds
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(desktop)
        if owner.options.screens.seats?[id]?.screen == nil, group.extensionTarget != nil, owner.surface?.window is DisplayWindow,
           panel.screen != primary, panel.screen != nil { stage.toggleDisplay() }
    }

    func windowWillClose(_ notification: Notification) {
        // Once detached we can no longer identify the last local monitor.
        group?.rememberDesk()
        guard detachWindow() != nil else { return }
        group?.remove(self)
    }

    func hideWindow() { detachWindow()?.close() }

    private func detachWindow() -> NSWindow? {
        guard let window else { return nil }
        window.delegate = nil
        self.window = nil
        desktop.stage?.leave()
        desktop.stage?.restoreWindow()
        desktop.removeFromSuperview()
        desktop.stage = nil
        return window
    }

    func close() -> Task<Void, Never>? {
        hideWindow()
        desktop.removeFromSuperview()
        session.disconnect()
        return session.cleanup
    }
}
