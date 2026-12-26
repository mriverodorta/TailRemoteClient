import TailRoveCore
import SwiftUI

struct DeskSeat: Codable, Equatable {
    let monitor: String
    let relative: CGRect
    let fullScreen: Bool

    @MainActor static func identifier(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    @MainActor var screen: NSScreen? {
        let matches = NSScreen.screens.filter { Self.identifier($0) == monitor }
        return matches.count == 1 ? matches.first : nil
    }

    @MainActor static func capture(_ window: NSWindow?) -> Self? {
        guard let window, let screen = window.screen, let monitor = identifier(screen) else { return nil }
        let area = screen.visibleFrame, frame = window.frame
        guard area.width > 0, area.height > 0 else { return nil }
        return Self(monitor: monitor, relative: CGRect(x: (frame.minX - area.minX) / area.width,
            y: (frame.minY - area.minY) / area.height, width: frame.width / area.width,
            height: frame.height / area.height), fullScreen: window is DisplayWindow)
    }

    func frame(in area: CGRect, minimum: CGSize) -> CGRect? {
        guard area.width >= minimum.width, area.height >= minimum.height,
              [relative.minX, relative.minY, relative.width, relative.height].allSatisfy(\.isFinite),
              relative.width > 0, relative.height > 0 else { return nil }
        let w = min(area.width, max(minimum.width, relative.width * area.width))
        let h = min(area.height, max(minimum.height, relative.height * area.height))
        return CGRect(x: min(area.maxX - w, max(area.minX, area.minX + relative.minX * area.width)),
                      y: min(area.maxY - h, max(area.minY, area.minY + relative.minY * area.height)),
                      width: w, height: h)
    }
}

struct DisplaySettings: Codable, Equatable {
    var preferred: String?
    var virtualResolution: VirtualResolution?
    // The last verified automatic match belongs to the workspace, not the
    // preset used when explicitly adding a new desktop.
    var matchedVirtual: ScreenMode?
    var nativeStreams: Bool?
    var positions = [String: CGPoint]()
    // Absence means enabled, including profiles saved by previous versions.
    var keepVirtual: Bool?
    var rememberLayout: Bool?
    var restoreWindows: Bool?
    var lastLayout: DisplayLayout?
    var lastExtended: Bool?
    var displayIDs: [String]?
    var seats: [String: DeskSeat]?
    var adaptive: Bool?
    var detailDisplay: String?

    mutating func remember(_ layout: DisplayLayout, extended: Bool) {
        lastLayout = rememberLayout != false && layout != .single ? layout : nil
        lastExtended = lastLayout != nil && extended ? true : nil
        if lastExtended != true { matchedVirtual = nil }
        if lastLayout == nil { displayIDs = nil; seats = nil }
    }

    func startupMatch(local: ScreenMode?, destinationAvailable: Bool) -> ScreenMode? {
        guard rememberLayout != false, lastExtended == true else { return nil }
        if lastLayout == .combined { return matchedVirtual }
        // Older profiles have only a full-screen seat. If the monitor was
        // replaced or its scaling changed, use its current mode from frame one.
        guard lastLayout == .windows, destinationAvailable,
              matchedVirtual != nil || seats?["virtual"]?.fullScreen == true else { return nil }
        return local
    }

    func resume(for rows: [Host.Display]) -> DisplayLayout? {
        guard rememberLayout != false, let lastLayout, lastLayout != .single else { return nil }
        let count = rows.filter { $0.kind == .physical }.count
        guard lastExtended == true ? count == 1 : count > 1 else { return nil }
        // An older profile has no inventory. Do not expand a legacy pair
        // to three or more desktops without an explicit layout selection.
        if displayIDs == nil && count > 2 { return nil }
        if let displayIDs {
            let present = rows.filter { $0.kind == .physical }.map(\.id).sorted()
            guard displayIDs.sorted() == present, Set(present).count == present.count else { return nil }
        }
        return lastLayout
    }
}

extension Host.Display {
    var title: String {
        let text = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? (kind == .virtual ? "TailRemote Display" : "Display") : text
    }
    var pixelSize: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else { return nil }
        return "\(pixelWidth) × \(pixelHeight)"
    }
    var logicalSize: CGSize {
        CGSize(width: min(32768, max(1, width ?? pixelWidth ?? 16)),
               height: min(32768, max(1, height ?? pixelHeight ?? 10)))
    }
    func label(_ number: Int) -> String {
        "\(number) · \(title)" + (primary == true ? " · Main" : "") + (kind == .virtual ? " · Virtual" : "")
    }
}

// Map Core Graphics desktop coordinates (top-left origin) into the selector.
// Server-only connections supply sizes but no origins. Keep their editable map
// separate from the remote Mac's system display settings.
enum DisplayMap {
    static func frames(_ rows: [Host.Display], in size: CGSize, origins: [String: CGPoint],
                       saved: [String: CGPoint]) -> [CGRect] {
        guard !rows.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let live = rows.allSatisfy { origins[$0.id] != nil }
        var edge: CGFloat = 0
        let rects = rows.map { row -> CGRect in
            let dimensions = row.logicalSize
            let fallback = CGPoint(x: edge, y: -dimensions.height/2)
            let origin = live ? origins[row.id] ?? fallback : fallback
            edge += dimensions.width
            return CGRect(origin: origin, size: dimensions)
        }
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        // Leave enough vertical room to place two screens above one another
        // when we do not have the host's actual coordinates.
        let heightScale = live ? size.height / bounds.height : size.height / (2 * bounds.height)
        let scale = min(size.width / bounds.width, heightScale)
        return zip(rows, rects).map { row, rect in
            var center = CGPoint(x: size.width/2 + (rect.midX - bounds.midX) * scale,
                                 y: size.height/2 + (rect.midY - bounds.midY) * scale)
            let extent = CGSize(width: max(26, rect.width * scale - 6), height: max(24, rect.height * scale - 6))
            if !live, let point = saved[row.id] {
                center = CGPoint(x: point.x * size.width, y: point.y * size.height)
            }
            let x = min(size.width - extent.width, max(0, center.x - extent.width/2))
            let y = min(size.height - extent.height, max(0, center.y - extent.height/2))
            return CGRect(origin: CGPoint(x: x, y: y), size: extent)
        }
    }
}

extension VideoReadout {
    // Reserve only shortcuts with an available destination. Zero restores Automatic.
    func displayShortcut(_ code: UInt16, flags: NSEvent.ModifierFlags, repeated: Bool) -> Bool {
        if code == 29, actualPixels, flags.intersection([.control,.command,.option,.shift]) == [.control,.command,.option] {
            if !repeated { actualPixels = false }
            return true
        }
        guard let chooseDisplay, !displays.isEmpty,
              flags.intersection([.control,.command,.option,.shift]) == [.control,.command],
              let index = [29,18,19,20,21,23,22,26,28,25].firstIndex(of: Int(code)),
              index <= displays.count, displays.count > 1 || manual != nil else { return false }
        if !repeated { chooseDisplay(index == 0 ? nil : displays[index - 1].id) }
        return true
    }
}

private typealias ScreenState<T> = SwiftUI.State<T>

// Shrink the entire label with its slot. An animated clip alone would show
// fragments of both numbers while the selected display changes.
private struct ResolutionReveal: AnimatableModifier {
    nonisolated var fraction: CGFloat
    let width: CGFloat
    nonisolated var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }
    func body(content: Content) -> some View {
        content.frame(width: width)
            .scaleEffect(fraction)
            .opacity(Double(fraction))
            .frame(width: width * fraction)
            .clipped()
    }
}

// Draw the numeral inside one screen. Overlapping SF Symbols leave no
// clear area for a number and their optical bounds vary with the symbol.
struct MonitorSlots {
    let width, gap, icon, arrow, label: CGFloat
    init(size: ControlSize, count: Int) {
        let compact = size == .small, mini = size == .mini
        width = mini ? 78 : compact ? 130 : 184
        gap = mini ? 2 : compact ? 3 : 4
        icon = mini ? 19 : compact ? (count > 2 ? 20 : 24) : (count > 3 ? 23 : 27)
        arrow = compact ? 14 : 16
        label = mini ? 0 : max(0, width - arrow - CGFloat(count) * icon - CGFloat(max(0, count - 1)) * gap)
    }
}

private struct NumberedMonitor: View {
    let number: Int
    let size: ControlSize
    private var mini: Bool { size == .mini }
    private var large: Bool { size == .regular }
    var body: some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: mini ? 2 : 2.5, style: .continuous)
                .strokeBorder(lineWidth: large ? 1.5 : 1.25)
                .frame(width: mini ? 15 : large ? 20 : 16, height: mini ? 11 : large ? 15 : 12)
                .overlay {
                    Text(String(number))
                        .font(.system(size: mini ? 8 : large ? 11 : 9, weight: .bold, design: .rounded))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: mini ? 12 : large ? 16 : 13)
                }
            Rectangle().frame(width: 2, height: mini ? 1 : 1.5)
            Capsule().frame(width: large ? 9 : 7, height: mini ? 1 : 1.5)
        }
        .accessibilityHidden(true)
    }
}

struct DisplayStrip: View {
    @ObservedObject var readout: VideoReadout
    let resolution: String
    let kind: DisplayKind
    @Environment(\.controlSize) private var size
    @Environment(\.accessibilityReduceMotion) private var reduce
    @ScreenState private var open = false
    private var mini: Bool { size == .mini }
    private var slots: MonitorSlots { MonitorSlots(size: size, count: visible.count) }
    private var width: CGFloat { slots.width }
    private var rows: [Host.Display] { readout.displays }
    private var current: Host.Display? { rows.first { $0.id == readout.activeDisplay } }
    private var selected: String { current?.id ?? rows.first?.id ?? "" }
    private var activeSize: String {
        // The stream still displays the old frame size until the first frame arrives.
        readout.switching ? current?.pixelSize ?? resolution : resolution
    }
    private var visible: [Int] {
        var list = Array(rows.indices.prefix(size == .regular ? 4 : 3))
        if let index = rows.firstIndex(where: { $0.id == selected }), !list.contains(index), !list.isEmpty {
            list[list.count - 1] = index
        }
        return list
    }
    var body: some View {
        HStack(spacing: 0) {
            if readout.preparing || readout.layout == .combined {
                Button { open = true } label: {
                    HStack(spacing: 5) {
                        if !mini {
                            Image(systemName: readout.preparing ? "hourglass" : "rectangle.split.2x1")
                        }
                        Text(readout.preparing ? "Connecting…" : "\(readout.streamCount) displays")
                            .font(.system(size: mini ? 10 : 12, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }.frame(maxWidth: .infinity).contentShape(Rectangle())
                }.help("Show display options")
                .accessibilityLabel("Display options")
                .accessibilityValue(readout.preparing ? "Connecting" : "\(readout.streamCount) displays")
            } else if rows.count < 2 {
                Button { open = true } label: {
                    HStack(spacing: 5) {
                        if !mini {
                            Image(systemName: kind == .physical ? "display" : "rectangle.on.rectangle")
                            if size == .regular { Text(kind.rawValue) }
                        }
                        pixels(activeSize)
                    }.frame(maxWidth: .infinity).contentShape(Rectangle())
                }
                .help((current?.title ?? kind.rawValue) + " · " + activeSize + " · Display options")
                .accessibilityLabel("Display options, \(current?.title ?? kind.rawValue), \(activeSize)")
            } else {
                let slots = slots
                VStack(spacing: 0) {
                    HStack(spacing: slots.gap) {
                        ForEach(visible, id: \.self) { index in
                            let row = rows[index]
                            let active = row.id == selected
                            Button {
                                if active { open = true } else { readout.chooseDisplay?(row.id) }
                            } label: {
                                HStack(spacing: 0) {
                                    NumberedMonitor(number: index + 1, size: size)
                                        .frame(width: slots.icon, height: mini ? 15 : 25)
                                    if !mini {
                                        pixels(active ? activeSize : row.pixelSize ?? "")
                                            .padding(.trailing, 4)
                                            .modifier(ResolutionReveal(fraction: active ? 1 : 0, width: slots.label))
                                    }
                                }
                                .foregroundStyle(active ? Color.accentColor : Color.primary)
                                .background(Color.accentColor.opacity(active ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(row.label(index + 1))
                            .accessibilityValue(active ? activeSize : "")
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .help(row.label(index + 1) + (index < 9 ? " · ⌃⌘\(index + 1)" : ""))
                        }
                    }
                    .animation(reduce ? nil : .easeInOut(duration: 0.23), value: selected)
                    if mini {
                        pixels(activeSize).frame(width: width - 16, height: 11)
                            .animation(reduce ? nil : .easeInOut(duration: 0.23), value: activeSize)
                    }
                }
            }
            Button { open = true } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .frame(width: slots.arrow, height: 25).contentShape(Rectangle())
            }
            .help("Displays, arrangement and preferred screen")
            .accessibilityLabel("Display options")
        }
        .buttonStyle(.plain)
        .frame(width: width)
        .disabled(rows.isEmpty)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            DisplaySelector(readout: readout, dismiss: { open = false })
                .onAppear { readout.selectorVisible = true }
                .onDisappear { readout.selectorVisible = false }
        }
    }

    private func pixels(_ label: String) -> some View {
        let compact = size != .regular || visible.count == 4
        return Text(verbatim: compact ? label.replacingOccurrences(of: " ", with: "") : label)
            .font(.system(size: mini ? 10 : size == .small ? 9 : 12).monospacedDigit())
            .lineLimit(1).minimumScaleFactor(0.72)
            .contentTransition(mini && !reduce ? .numericText() : .identity)
    }
}

struct DisplaySelector: View {
    @ObservedObject var readout: VideoReadout
    let dismiss: () -> Void
    @ScreenState private var editing = false
    @ScreenState private var failure = false
    private var rows: [Host.Display] { readout.displays }
    private var live: Bool { !rows.isEmpty && rows.allSatisfy { readout.arrangement[$0.id] != nil } }

    private var extending: Bool {
        readout.layout == .single && readout.extendDesktop != nil &&
            rows.filter { $0.kind == .physical }.count == 1
    }

    @ScreenState private var physicalChoice: ScreenMode?
    @ScreenState private var confirmPhysical = false
    @ViewBuilder private var physicalDisplay: some View {
        if readout.layout == .single, readout.managePhysical != nil, !readout.preparing, !readout.inputBlocked,
           let row = rows.first(where: { $0.id == readout.activeDisplay }), row.isVirtual == false,
           !row.physicalModes.isEmpty || row.canRestore == true {
            Menu("Physical resolution · " + (ScreenMode(row)?.label ?? "Current")) {
                if row.canRestore == true {
                    Button("Restore original resolution") { physicalChoice = nil; confirmPhysical = true }
                    Divider()
                }
                ForEach(row.physicalModes, id: \.label) { mode in
                    Button(mode.label) { physicalChoice = mode; confirmPhysical = true }
                        .disabled(mode.matches(row))
                }
            }
            .alert("Change the remote Mac’s physical display?", isPresented: $confirmPhysical) {
                Button(physicalChoice.map { "Apply " + $0.label } ?? "Restore original") {
                    let apply = readout.managePhysical, choice = physicalChoice
                    dismiss()
                    DispatchQueue.main.async { apply?(row, choice) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This changes the screen for anyone at the remote Mac. Its windows may move.")
            }
        }
    }

    @ScreenState private var pendingRemoval: Host.Display?

    private func manage(_ action: VirtualDisplayAction) {
        let apply = readout.manageVirtual
        dismiss()
        DispatchQueue.main.async { apply?(action) }
    }

    @ScreenState private var draft: ResolutionDraft?
    private var virtual: Host.Display? { rows.first { $0.kind == .virtual } }
    private var localMode: ScreenMode? { readout.extensionTarget?()?.mode }
    private var defaultChoice: VirtualResolution { readout.screenSettings.virtualResolution ?? .main }
    private var currentDraft: ResolutionDraft {
        if let draft { return draft }
        let mode = defaultChoice.resolve(rows, local: localMode)
        if let virtual, let actual = ScreenMode(virtual), mode != actual {
            return ResolutionDraft(.fixed(actual), mode: actual)
        }
        return ResolutionDraft(defaultChoice, mode: mode)
    }
    private var resolution: VirtualResolution? { currentDraft.choice }

    @ViewBuilder private var virtualDisplay: some View {
        let physical = rows.filter { $0.kind == .physical }.count
        if readout.manageVirtual != nil, !readout.preparing, physical > 0,
           readout.layout == .single || physical == 1 {
            VStack(alignment: .leading, spacing: 7) {
                if let pendingRemoval {
                    Text("Remove Virtual Display?").font(.subheadline.weight(.semibold))
                    Text("macOS may move windows to the physical display. Any extra view will close.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Cancel") { self.pendingRemoval = nil }
                        Button("Remove", role: .destructive) { manage(.remove(pendingRemoval)) }
                            .accessibilityLabel("Confirm Remove Virtual Display")
                    }
                } else {
                    let allowed = virtual.map { readout.canManageVirtual?($0) == true } ?? true
                    let chosen = resolution?.resolve(rows, local: localMode)
                    HStack {
                        Label("Virtual Display", systemImage: "display").font(.subheadline.weight(.semibold))
                        Spacer()
                        if let virtual {
                            Button("Remove Virtual Display") { pendingRemoval = virtual }.disabled(!allowed)
                        }
                    }
                    if allowed {
                        ResolutionControl(draft: Binding(get: { currentDraft }, set: { draft = $0 }),
                                          main: VirtualResolution.main.resolve(rows, local: nil), local: localMode,
                                          editCustom: { readout.desktop?.stage?.pauseCapture() })
                        HStack(spacing: 6) {
                            if let chosen {
                                Text(verbatim: chosen.label).monospacedDigit().lineLimit(1)
                            } else {
                                Text(verbatim: "640 × 600 minimum · \(currentDraft.retina ? 4096 : 8192) max per side")
                            }
                            Spacer()
                            if let virtual {
                                Button("Apply Resolution") {
                                    if let resolution { manage(.resize(virtual, resolution)) }
                                }.disabled(chosen == nil || (chosen?.matches(virtual) == true && (draft == nil || resolution == defaultChoice)))
                            } else {
                                Button("Add Virtual Display") {
                                    if let resolution { manage(.add(resolution)) }
                                }.disabled(chosen == nil)
                            }
                        }.font(.caption)
                        if virtual != nil && !readout.extensionAlive && readout.createdVirtual?() != true {
                            Text("This display already exists on the remote Mac. Changes affect that Mac.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("This display has a temporary resolution from another session.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(readout.inputBlocked)
        }
    }

    private func save(_ settings: DisplaySettings) {
        failure = readout.saveScreens?(settings) != true
        if !failure { readout.screenSettings = settings }
    }

    private func preference(_ key: WritableKeyPath<DisplaySettings, Bool?>) -> Binding<Bool> {
        Binding(get: { readout.screenSettings[keyPath: key] != false }, set: { enabled in
            var next = readout.screenSettings
            next[keyPath: key] = enabled ? nil : false
            if key == \.rememberLayout {
                if !enabled { next.remember(.single, extended: false) }
                else if readout.layout != .single {
                    next.remember(readout.layout, extended: rows.contains { $0.kind == .virtual } &&
                                  rows.filter { $0.kind == .physical }.count == 1)
                }
            }
            save(next)
        })
    }

    // Each window controls its own stream. In Combined, offer one row for
    // every connected display, even when several have identical dimensions.
    private var spaceTargets: [VideoReadout] {
        let targets = [readout] + (readout.layout == .combined ? readout.children : [])
        return targets.sorted { a, b in
            let i = rows.firstIndex { $0.id == a.activeDisplay } ?? 0
            let j = rows.firstIndex { $0.id == b.activeDisplay } ?? 0
            return i < j
        }
    }

    private var spaces: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Remote Spaces").font(.subheadline.weight(.semibold))
            ForEach(Array(spaceTargets.enumerated()), id: \.offset) { _, stream in
                let index = rows.firstIndex { $0.id == stream.activeDisplay }
                let label = index.map { rows[$0].label($0 + 1) } ?? "Current display"
                HStack(spacing: 6) {
                    Text(label).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    ForEach(SpaceAction.allCases, id: \.self) { action in
                        Button {
                            if stream.desktop?.sendSpace(action) != true {
                                readout.desktop?.showNotice("Release held keys and wait for the display to reconnect.")
                            }
                            dismiss()
                        } label: {
                            Image(systemName: action.symbol).frame(width: 17)
                        }
                        .help(action.rawValue)
                        .accessibilityLabel(action.rawValue + " on " + label)
                    }
                }
                .disabled(readout.preparing || readout.inputBlocked || stream.inputBlocked || stream.desktop?.inputReady != true)
            }
        }
    }

    private func select(_ id: String?) {
        readout.chooseDisplay?(id)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Displays").font(.headline)
                Spacer()
                if !live && !readout.isAdditional && rows.count > 1 {
                    Button(editing ? "Done" : "Arrange") { editing.toggle() }
                }
            }
            if readout.switching, let reconnect = readout.reconnectDisplay {
                Button("Reconnect to verify display") { dismiss(); reconnect() }
            }
            if let note = readout.companionNote {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !editing { physicalDisplay; virtualDisplay }
            if readout.selectLayout != nil && (extending || readout.layout != .single || rows.filter({ $0.kind == .physical }).count > 1) {
                HStack(spacing: 4) {
                    ForEach(DisplayLayout.allCases, id: \.self) { mode in
                        Button {
                            let extend = extending && mode != .single ? readout.extendDesktop : nil
                            let choice = virtual == nil ? resolution : defaultChoice
                            let select = readout.selectLayout
                            dismiss()
                            DispatchQueue.main.async {
                                if let extend, let choice { extend(mode, choice) }
                                else { select?(mode) }
                            }
                        } label: {
                            Text(mode.rawValue).font(.system(size: 12, weight: .medium))
                                .lineLimit(1).padding(.horizontal, 9).frame(height: 26)
                                .background(readout.layout == mode ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(readout.layout == mode ? Color.white : Color.primary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(readout.layout == mode ? .isSelected : [])
                        .disabled(readout.preparing ? mode != .single :
                            readout.inputBlocked || mode == readout.layout || (extending && virtual == nil && resolution?.resolve(rows, local: localMode) == nil))
                    }
                }
                .padding(3).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                if !readout.isAdditional && readout.layout == .single {
                    Toggle("Optimize multiple displays for motion", isOn: Binding(
                        get: { readout.screenSettings.nativeStreams != true },
                        set: { enabled in
                            var next = readout.screenSettings
                            next.nativeStreams = enabled ? nil : true
                            save(next)
                        }))
                        .disabled(readout.preparing)
                        .help("Reduce stream resolution on large displays to target 60 FPS. Remote desktops keep their size.")
                    if readout.screenSettings.nativeStreams != true {
                        Toggle("Adapt secondary streams under sustained load", isOn: Binding(
                            get: { readout.screenSettings.adaptive == true },
                            set: { enabled in
                                var next = readout.screenSettings
                                next.adaptive = enabled
                                save(next)
                            }))
                            .help("Change secondary video detail during playback. Older servers may reconnect that stream. Off by default.")
                        if readout.screenSettings.adaptive == true {
                            Picker("Preserve detail", selection: Binding(get: { readout.screenSettings.detailDisplay ?? "" },
                                set: { id in
                                    var next = readout.screenSettings
                                    next.detailDisplay = id.isEmpty ? nil : id
                                    save(next)
                                })) {
                                Text("Main stream").tag("")
                                ForEach(rows, id: \.id) { row in Text(row.title).tag(row.id) }
                                if !rows.contains(where: { $0.id == "virtual" }) { Text("Virtual display").tag("virtual") }
                            }
                        }
                    }
                }
                Text(layoutHint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rows.count > 1 {
                diagram
                if editing {
                    HStack {
                        Text("Drag screens to match your desk.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") {
                            var next = readout.screenSettings
                            next.positions = [:]
                            save(next)
                        }
                    }
                } else if !readout.isAdditional {
                    Text(live ? "Arrangement from the remote Mac" : "Viewer layout · Arrange to match your desk")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !editing && !rows.isEmpty && !readout.preparing {
                spaces
                Divider()
            }
            Button { select(nil) } label: {
                HStack {
                    Image(systemName: "wand.and.stars")
                    Text("Automatic")
                    if readout.manual == nil { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    Spacer()
                    Text("⌃⌘0").foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, screen in
                        Button { select(screen.id) } label: {
                            HStack {
                                Text(screen.label(index + 1)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if screen.id == readout.activeDisplay {
                                    Text(screen.pixelSize ?? "").monospacedDigit()
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                                if index < 9 { Text("⌃⌘\(index + 1)").foregroundStyle(.secondary) }
                            }.frame(height: 26).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(height: min(150, CGFloat(rows.count) * 30))
            if !readout.isAdditional {
                Divider()
                DisclosureGroup("Workspace for this Mac") {
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle("Keep virtual display until disconnect", isOn: preference(\.keepVirtual))
                            .help("Single stops the second video stream. Turn this off to remove a hidden desktop.")
                        Toggle("Remember display layout", isOn: preference(\.rememberLayout))
                            .help("Reopen the last multi-display layout on the next connection.")
                        Toggle("Restore window positions on reconnect", isOn: preference(\.restoreWindows))
                            .help("On the remote Mac, open TailRove → Settings → Access. Enable Move windows on this Mac and allow workspace restore for this viewer.")
                        Text("On the remote Mac, enable window management and workspace restore in TailRove → Settings → Access.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.top, 6).disabled(readout.preparing)
                }
                Picker("Start on", selection: Binding(get: { readout.screenSettings.preferred ?? "" }, set: { id in
                    var next = readout.screenSettings
                    next.preferred = id.isEmpty ? nil : id
                    save(next)
                })) {
                    Text("Main display").tag("")
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if row.kind == .physical { Text(row.label(index + 1)).tag(row.id) }
                    }
                    if let id = readout.screenSettings.preferred, !rows.contains(where: { $0.id == id }) {
                        Text("Preferred display unavailable").tag(id)
                    }
                }
                Text(failure ? "Couldn’t save. Review this computer’s settings." :
                        "Applies on the next connection. If unavailable, the main display opens.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.regular).font(.body).padding(16).frame(width: 372)
        .task {
            await readout.refreshHost?()
            if rows.count > 1 && readout.layout == .single { await readout.refreshArrangement?() }
        }
        .onChange(of: virtual?.id) { _, _ in draft = nil; pendingRemoval = nil }
        .onChange(of: live) { _, available in if available { editing = false } }
        .onChange(of: rows.count) { _, count in if count < 2 { editing = false } }
    }

    private var layoutHint: String {
        if readout.preparing { return "Updating displays… Choose Single to keep one view." }
        switch readout.layout {
        case .single:
            if extending { return "Combined and Separate Windows open both desktops and renegotiate audio." }
            return "Older servers may reconnect to resize video. Both layouts pause display matching and release Grab Audio."
        case .combined:
            return "Choose a screen below to view it alone. Bandwidth covers all screens. Other readings follow the original screen."
        case .windows:
            return "Choose a screen to bring its window forward. Closing the original viewer disconnects all screens."
        }
    }

    private var diagram: some View {
        GeometryReader { proxy in
            let frames = DisplayMap.frames(rows, in: proxy.size, origins: readout.arrangement,
                                           saved: readout.screenSettings.positions)
            ForEach(Array(zip(rows.indices, frames)), id: \.0) { index, frame in
                let row = rows[index]
                let included = row.kind == .physical || readout.streamCount == rows.count
                MapScreen(number: index + 1, frame: frame, active: readout.layout == .combined ? included : readout.activeDisplay == row.id,
                          editing: editing, select: { select(row.id) }) { center in
                    var next = readout.screenSettings
                    next.positions[row.id] = CGPoint(x: min(1,max(0,center.x/proxy.size.width)),
                                                     y: min(1,max(0,center.y/proxy.size.height)))
                    save(next)
                }
                .accessibilityLabel(row.label(index + 1))
                .help(row.title)
            }
        }
        .frame(height: 132).padding(6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .clipped()
    }
}

private struct MapScreen: View {
    let number: Int
    let frame: CGRect
    let active, editing: Bool
    let select: () -> Void
    let move: (CGPoint) -> Void
    @GestureState private var drag = CGSize.zero
    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 5)
            .fill(active ? Color.accentColor : Color(nsColor: .darkGray))
            .frame(width: frame.width, height: frame.height)
            .overlay { Text("\(number)").font(.headline).foregroundStyle(.white) }
        Group {
            if editing {
                tile.gesture(DragGesture(coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { move(CGPoint(x: frame.midX + $0.translation.width, y: frame.midY + $0.translation.height)) })
            } else {
                Button(action: select) { tile }.buttonStyle(.plain)
            }
        }
        .position(x: frame.midX + drag.width, y: frame.midY + drag.height)
        .zIndex(drag == .zero ? 0 : 1)
    }
}
