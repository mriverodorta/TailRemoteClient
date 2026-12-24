import Foundation

@MainActor private final class DisplayHost: DisplayAPI {
    let primary = Host.Display(id: "panel", primary: true, isVirtual: false, canRestore: false,
                               width: 1728, height: 1117, pixelWidth: 3456, pixelHeight: 2234)
    var virtual: Host.Display?
    var previous: Host.Display?
    var shared = false
    var roundSize = false
    var failSwitch = false
    var duringCreation: (() -> Void)?
    var calls = [String]()

    func status() async throws -> Host {
        Host(platform: "macos", sessions: shared ? [.init(id: "viewer"), .init(id: "other")] : [.init(id: "viewer")],
             sameDevice: false, screenRecording: true, accessibility: true,
             displays: [primary, virtual].compactMap { $0 })
    }

    func configureVirtual(_ mode: ScreenMode, create: Bool) async throws -> Host.Display {
        calls.append(create ? "create" : "resize")
        duringCreation?()
        if !create { previous = virtual }
        let scale = mode.hiDPI ? 2 : 1
        let row = Host.Display(id: "virtual", primary: false, isVirtual: true, canRestore: !create,
                               width: mode.width, height: mode.height,
                               pixelWidth: mode.width * scale - (roundSize ? 2 : 0), pixelHeight: mode.height * scale)
        virtual = row
        return row
    }

    func selectDisplay(_ id: String, session: String) async throws {
        guard session == "viewer" else { throw ViewerError("Unexpected session") }
        calls.append(id)
        if failSwitch, id == "virtual" { throw ViewerError("Simulated switch failure") }
    }

    func resetVirtual(remove: Bool) async throws {
        calls.append(remove ? "remove" : "restore")
        virtual = remove ? nil : previous
        previous = nil
    }
}

@MainActor func checkDisplays() async throws {
    try checkHostWindows()
    let builtIn = try ScreenMode(size: CGSize(width: 1728, height: 1117), scale: 2)
    let external = try ScreenMode(size: CGSize(width: 1478, height: 1155), scale: 2)
    let standard = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
    let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(external)) as? [String: Any]
    guard payload?["width"] as? Int == 1478, payload?["height"] as? Int == 1155,
          payload?["hiDPI"] as? Bool == true, !standard.hiDPI,
          (try? ScreenMode(size: CGSize(width: 5000, height: 3000), scale: 2)) == nil else {
        throw ViewerError("Invalid virtual screen geometry")
    }
    let host = DisplayHost()
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    var selected = [String]()
    matcher.onSelection = { selected.append($0) }
    func update(_ mode: ScreenMode?, _ expected: [String]) async throws {
        host.calls.removeAll()
        matcher.update(mode)
        await matcher.waitForChanges()
        guard host.calls == expected else { throw ViewerError("Unexpected display operations: \(host.calls)") }
    }
    try await update(nil, [])
    try await update(builtIn, [])
    guard selected.isEmpty, host.primary.kind == .physical else { throw ViewerError("Unexpected display change") }
    try await update(external, ["create", "virtual"])
    guard selected == ["virtual"], host.virtual?.kind == .virtual,
          host.virtual?.pixelWidth == 2956, host.virtual?.pixelHeight == 2310 else {
        throw ViewerError("Retina scale lost")
    }
    try await update(external, [])
    try await update(builtIn, ["panel", "remove"])
    guard selected == ["virtual", "panel"] else { throw ViewerError("Incorrect display indicator after restoration") }
    selected.removeAll()
    try await update(nil, [])
    host.duringCreation = { matcher.update(nil) }
    host.calls.removeAll()
    matcher.update(external)
    await matcher.waitForChanges()
    await matcher.waitForChanges()
    guard host.calls == ["create", "remove"] else { throw ViewerError("Exit during display creation leaked a display") }
    host.duringCreation = nil
    host.roundSize = true
    try await update(external, ["create", "remove"])
    guard host.virtual == nil else { throw ViewerError("Rejected mode leaked a virtual display") }
    host.roundSize = false
    host.shared = true
    try await update(external, [])
    host.shared = false
    host.failSwitch = true
    try await update(external, ["create", "virtual", "panel", "remove"])
    guard !selected.contains("virtual") else { throw ViewerError("Reported a failed switch as virtual") }
    host.failSwitch = false
    _ = try await host.configureVirtual(standard, create: true)
    try await update(standard, ["virtual"])
    try await update(nil, ["panel"])
    try await update(external, ["resize", "virtual"])
    try await update(nil, ["panel", "restore"])
    guard let existing = host.virtual, standard.matches(existing) else {
        throw ViewerError("Changed an existing virtual display permanently")
    }
    host.calls.removeAll()
    matcher.choose("virtual")
    await matcher.waitForChanges()
    try await update(external, [])
    guard matcher.manual == "virtual", selected.last == "virtual" else { throw ViewerError("Manual selection failed") }
    matcher.choose("panel")
    await matcher.waitForChanges()
    guard selected.last == "panel", host.virtual != nil else { throw ViewerError("Physical display selection failed") }
    matcher.choose(nil)
    await matcher.waitForChanges()
    guard selected.last == "virtual" else { throw ViewerError("Automatic matching did not resume") }
    try await update(nil, ["panel", "restore"])
    matcher.choose("missing")
    await matcher.waitForChanges()
    guard matcher.manual == nil else { throw ViewerError("Unavailable display selected") }
    host.virtual = nil
    try await update(external, ["create", "virtual"])
    host.shared = true
    try await update(nil, ["panel"])
    guard matcher.deferred, host.virtual != nil else { throw ViewerError("Shared display cleanup lost") }
    host.shared = false
    await matcher.finish()
    guard host.virtual == nil else { throw ViewerError("Disconnect left a virtual display") }
    let changed = DisplayMatcher(api: host, session: "viewer", original: "panel")
    changed.update(external)
    await changed.waitForChanges()
    host.shared = true
    changed.update(nil)
    await changed.waitForChanges()
    host.shared = false
    _ = try await host.configureVirtual(standard, create: false)
    await changed.finish()
    guard let remaining = host.virtual, standard.matches(remaining) else {
        throw ViewerError("Removed an externally changed display")
    }
    print("Display matching, Retina, rapid exit, sharing, rollback and restoration passed")
}

@MainActor private func checkHostWindows() throws {
    let source = WindowScreen(id: 1, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117),
        usable: CGRect(x: 0, y: 38, width: 1728, height: 1079), virtual: false)
    let target = WindowScreen(id: 2, bounds: CGRect(x: -1478, y: -20, width: 1478, height: 1155),
        usable: CGRect(x: -1478, y: 4, width: 1478, height: 1131), virtual: true)
    let frame = CGRect(x: 928, y: 38, width: 800, height: 600)
    let moved = target.place(frame, from: source, resizable: true)
    let screens = [source, target]
    guard WindowScreen.owner(of: frame, screens: screens) == source,
          WindowScreen.owner(of: moved, screens: screens) == target,
          WindowScreen.owner(of: CGRect(x: 3000, y: 0, width: 80, height: 80), screens: screens) == nil,
          moved == CGRect(x: -800, y: 4, width: 800, height: 600),
          target.place(source.usable, from: source, resizable: true) == target.usable,
          target.place(source.usable, from: source, resizable: false).size == source.usable.size else {
        throw ViewerError("Incorrect virtual window placement")
    }
    let tiled = source.usable.insetBy(dx: 8, dy: 8)
    let unadjusted = WindowScreen(id: 1, bounds: source.bounds, usable: source.bounds, virtual: false)
    let filled = CGRect(x: 0, y: 33, width: 1728, height: 1084)
    let dockVisible = WindowScreen(id: 1, bounds: source.bounds,
        usable: CGRect(x: 0, y: 33, width: 1728, height: 1024), virtual: false)
    let desktop = CGRect(x: 1728, y: 30, width: 1539, height: 1125)
    let centered = CGRect(x: 1728, y: 50, width: 1539, height: 1084)
    guard WindowScreen.shouldRetry(centered, original: filled, requested: desktop, filled: true),
          !WindowScreen.shouldRetry(centered, original: filled, requested: desktop, filled: false),
          !WindowScreen.shouldRetry(centered.offsetBy(dx: 0, dy: 20), original: filled, requested: desktop, filled: true)
    else { throw ViewerError("Centered window retry or user move detection failed") }
    let half = CGRect(x: 0, y: 38, width: 864, height: 1079)
    guard target.place(tiled, from: source, resizable: true) == target.usable,
          source.restoredFrame(tiled, from: source, resizable: true) == tiled,
          source.place(target.usable, from: target, resizable: true) == source.usable,
          target.place(filled, from: unadjusted, resizable: true) == target.usable,
          target.place(filled, from: dockVisible, resizable: true) == target.usable,
          unadjusted.restoredFrame(filled, from: unadjusted, resizable: true) == filled,
          !source.isMaximized(half),
          !source.isMaximized(source.usable.insetBy(dx: 30, dy: 0)),
          target.place(half, from: source, resizable: true).size == half.size else {
        throw ViewerError("Maximized window fit or exact restoration failed")
    }
    print("Maximized and tiled window fit, original frame restoration and half-width preservation passed")
    let mac = Host.Display(id: "panel", primary: true, isVirtual: false, canRestore: false,
                           width: 1728, height: 1117, pixelWidth: 3456, pixelHeight: 2234)
    let virtual = Host.Display(id: "virtual", primary: false, isVirtual: true, canRestore: false,
                               width: 1478, height: 1155, pixelWidth: 2956, pixelHeight: 2310)
    func streaming(_ width: Int, _ height: Int, local: Bool = true, count: Int = 1) -> Bool {
        let connection = Host.Connection(id: "test", width: width, height: height)
        return Host(platform: "macos", sessions: Array(repeating: connection, count: count),
                    sameDevice: local, screenRecording: true, accessibility: true,
                    displays: [mac, virtual]).streamingVirtualDisplay
    }
    guard streaming(2956, 2310), !streaming(3456, 2234), !streaming(2956, 2310, local: false),
          !streaming(2956, 2310, count: 2), !streaming(2956, 2310, count: 0) else {
        throw ViewerError("Incorrect host window activation")
    }
    print("Host-only matching, window placement, scale, fixed sizes and display offsets passed")
}
