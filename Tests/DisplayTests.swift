@testable import TailRoveCore
import SwiftUI

@MainActor private final class DisplayHost: DisplayAPI {
    let primary = Host.Display(id: "panel", primary: true, isVirtual: false, canRestore: false,
                               width: 1728, height: 1117, pixelWidth: 3456, pixelHeight: 2234)
    var other = [Host.Display]()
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
             displays: [primary] + other + [virtual].compactMap { $0 })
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
    try checkDisplayGroup()
    try checkCrossDisplayDrag()
    try await checkExtension()
    try await checkStandaloneVirtual()
    try await checkVirtualResolutions()
    try await checkVirtualWindowFit()
    try await checkVirtualReconnect()
    try await checkWorkspace()
    try await checkMonitorSelection()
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

@MainActor private func checkVirtualResolutions() async throws {
    let host = DisplayHost()
    let main = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let standard = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
    let retina = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 2)
    let other = Host.Display(id: "wide", primary: false, isVirtual: false, canRestore: false,
                             width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080)
    let rows = [other, host.primary]
    let legacy = try JSONDecoder().decode(DisplaySettings.self, from: Data(#"{"positions":{}}"#.utf8))
    guard (legacy.virtualResolution ?? .main).resolve(rows, local: standard) == main,
          VirtualResolution.local.resolve(rows, local: standard) == standard else {
        throw ViewerError("Default virtual display did not follow the remote primary")
    }
    var draft = ResolutionDraft(.fixed(retina), mode: retina)
    guard draft.choice == .fixed(retina) else { throw ViewerError("Invalid virtual draft") }
    for width in ["", "abc", "-1", "639", "4097", "99999999999999999999"] {
        draft.width = width
        guard draft.choice == nil else { throw ViewerError("Invalid virtual width accepted") }
    }
    draft.width = "1920"
    draft.retina = false
    guard draft.choice == .fixed(standard) else { throw ViewerError("Retina toggle ignored") }
    let suite = "test.resolution." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    for pref in [VirtualResolution.fixed(retina), .local, .main] {
        let settings = DisplaySettings(virtualResolution: pref == .main ? nil : pref)
        guard ViewerOptions.saveScreens(settings, for: "one", store: store),
              ViewerOptions.read("one", store: store).screens.virtualResolution == settings.virtualResolution,
              ViewerOptions.read("two", store: store).screens.virtualResolution == nil else {
            throw ViewerError("Per-computer virtual mode changed")
        }
    }
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    try await matcher.addVirtual(main, beside: "panel")
    let original = host.virtual!
    let first = try await matcher.resizeVirtual(original, to: standard, active: "panel")
    guard matcher.canManage(first), matcher.createdVirtual, standard.matches(first),
          host.calls == ["create","resize"] else { throw ViewerError("Resizing replaced the screen") }
    host.shared = true
    for id in [nil, "foreign"] as [String?] {
        var refused = false
        do { _ = try await matcher.resizeVirtual(first, to: retina, active: "panel", additionalSession: id) }
        catch is ViewerError { refused = true }
        guard refused else { throw ViewerError("Changed a shared display") }
    }
    let second = try await matcher.resizeVirtual(first, to: retina, active: "panel", additionalSession: "other")
    var barrier = DisplayBarrier(count: 8, display: second, limit: 2304)
    let now = ContinuousClock.now
    guard !barrier.ready(count: 9, size: CGSize(width: 1920, height: 1080), now: now),
          !barrier.ready(count: 10, size: CGSize(width: 2304, height: 1296), now: now),
          barrier.ready(count: 11, size: CGSize(width: 2304, height: 1296), now: now + .milliseconds(150)) else {
        throw ViewerError("Scaled resize barrier did not verify the new video")
    }
    host.shared = false
    try await matcher.removeVirtual(second, active: "panel")
    guard host.calls == ["create", "resize", "resize", "remove"], host.virtual == nil else {
        throw ViewerError("Resize lost removal rights")
    }
    let existing = try await host.configureVirtual(main, create: true)
    let resized = try await matcher.resizeVirtual(existing, to: standard, active: "panel")
    guard !matcher.createdVirtual, matcher.canManage(resized), !matcher.canManage(existing) else {
        throw ViewerError("Resizing adopted a pre-existing display")
    }
    await matcher.finish()
    guard let restored = host.virtual, main.matches(restored), host.calls.last == "restore" else {
        throw ViewerError("Did not restore a pre-existing display")
    }
    print("Main-display default, custom dimensions, Retina, saved choices, live resizing, scaled streams and cleanup passed")
}

@MainActor private func checkVirtualWindowFit() async throws {
    let host = DisplayHost()
    let main = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let ipad = try ScreenMode(size: CGSize(width: 1539, height: 1155), scale: 2)
    let wide = try ScreenMode(size: CGSize(width: 3440, height: 1440), scale: 1)
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    try await matcher.addVirtual(main, beside: "panel")
    let initial = host.virtual!
    host.shared = true
    func target(_ row: Host.Display, _ screen: ScreenMode, full: Bool = false) -> ScreenMode? {
        matcher.virtualWindowTarget(row, screen: screen, fullScreen: full)
    }
    guard target(initial, ipad) == nil, !matcher.followsWindow,
          target(initial, main, full: true) == nil, matcher.followsWindow,
          target(initial, ipad) == ipad else {
        throw ViewerError("The first matching full-screen window did not enable monitor changes")
    }
    func resize(_ row: Host.Display, _ mode: ScreenMode, automatic: Bool = true) async throws -> Host.Display {
        try await matcher.resizeVirtual(row, to: mode, active: "panel", additionalSession: "other", automatic: automatic)
    }
    let fitted = try await resize(initial, ipad)
    for _ in 0..<5 {
        guard ipad.matches(fitted), matcher.manual == "panel", matcher.createdVirtual,
              target(fitted, ipad) == nil, target(fitted, ipad, full: true) == nil,
              target(initial, wide) == nil, host.calls == ["create", "resize"] else {
            throw ViewerError("The virtual desktop changed while toggling full screen on the same monitor")
        }
    }
    var barrier = DisplayBarrier(count: 2, display: fitted, limit: 2304)
    let now = ContinuousClock.now
    let size = CGSize(width: 2304, height: 1728)
    guard !barrier.ready(count: 3, size: CGSize(width: 2304, height: 1490), now: now),
          !barrier.ready(count: 4, size: size, now: now),
          barrier.ready(count: 5, size: size, now: now + .milliseconds(150)) else {
        throw ViewerError("Scaled iPad frame failed the input safety check")
    }
    var scaled = DisplayBarrier(count: 7, display: fitted, limit: 2304)
    let observed = CGSize(width: 2052, height: 1540)
    let later = now + .seconds(1)
    var status = try await host.status()
    status.sessions = [.init(id: "viewer", width: 2052, height: 1540), .init(id: "other", width: 2304, height: 1490)]
    scaled.verify(status, session: "other")
    guard scaled.needsVerification(count: 8, size: observed, now: later),
          !scaled.ready(count: 8, size: observed, now: later),
          !scaled.ready(count: 9, size: observed, now: later + .milliseconds(200)),
          !scaled.ready(count: 10, size: CGSize(width: 2304, height: 1490), now: later + .milliseconds(400)),
          !scaled.ready(count: 11, size: CGSize(width: 2304, height: 1490), now: later + .milliseconds(600)) else {
        throw ViewerError("Accepted a different stream or an outdated frame")
    }
    status.sessions?[1].width = 2052
    status.sessions?[1].height = 1540
    scaled.verify(status, session: "other")
    guard !scaled.ready(count: 12, size: observed, now: later + .milliseconds(800)),
          scaled.ready(count: 13, size: observed, now: later + .seconds(1)) else {
        throw ViewerError("Failed to verify the host's retained encoder scale")
    }
    guard target(fitted, wide) == wide else { throw ViewerError("Missed windowed monitor change") }
    let moved = try await resize(fitted, wide)
    guard target(moved, wide) == nil, target(moved, wide, full: true) == nil,
          target(moved, main) == main, host.calls == ["create", "resize", "resize"] else {
        throw ViewerError("Moving did not retain the monitor resolution")
    }
    let custom = try await resize(moved, main, automatic: false)
    guard !matcher.followsWindow, target(custom, ipad) == nil, target(custom, ipad, full: true) == ipad else {
        throw ViewerError("Manual resolution did not suspend following until the next full screen")
    }
    let again = try await resize(custom, ipad)
    guard target(again, ipad) == nil, matcher.followsWindow else { throw ViewerError("Matching did not resume") }
    host.shared = false
    await matcher.finish()
    let existing = try await host.configureVirtual(main, create: true)
    let next = DisplayMatcher(api: host, session: "viewer", original: "panel")
    guard !matcher.followsWindow, next.virtualWindowTarget(existing, screen: ipad, fullScreen: true) == nil else { throw ViewerError("Adopted another virtual display") }
    print("Retained Sidecar resolution, repeated toggles, scaled frames, monitor moves, manual override and ownership passed")
}

@MainActor private func checkVirtualReconnect() async throws {
    let host = DisplayHost()
    let main = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let ipad = try ScreenMode(size: CGSize(width: 1539, height: 1155), scale: 2)
    let other = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
    let suite = "test.virtual.resume." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    var settings = DisplaySettings(virtualResolution: .fixed(other))
    settings.remember(.windows, extended: true)
    guard settings.startupMatch(local: ipad, destinationAvailable: true) == nil else {
        throw ViewerError("Windowed custom resolution was overridden")
    }
    let first = DisplayMatcher(api: host, session: "viewer", original: "panel")
    try await first.addVirtual(main, beside: "panel")
    _ = try await first.resizeVirtual(host.virtual!, to: ipad, active: "panel", automatic: true)
    settings.matchedVirtual = first.matchedVirtual
    guard settings.matchedVirtual == ipad, ViewerOptions.saveScreens(settings, for: "remote", store: store) else {
        throw ViewerError("Could not save the matched virtual mode")
    }
    await first.finish()
    let saved = ViewerOptions.read("remote", store: store).screens
    guard saved.virtualResolution == .fixed(other), saved.matchedVirtual == ipad,
          ViewerOptions.read("another", store: store).screens.matchedVirtual == nil,
          saved.startupMatch(local: other, destinationAvailable: true) == other,
          saved.startupMatch(local: main, destinationAvailable: false) == nil,
          let start = saved.startupMatch(local: ipad, destinationAvailable: true), start == ipad else {
        throw ViewerError("Incorrect virtual mode after a monitor or computer change")
    }
    let next = DisplayMatcher(api: host, session: "viewer", original: "panel")
    next.choose("panel")
    await next.waitForChanges()
    host.calls.removeAll()
    var workspaceMode: ScreenMode?
    next.workspace = { _ in workspaceMode = host.virtual.flatMap(ScreenMode.init); return true }
    _ = try await next.extend(start, anchor: "panel", followWindow: true)
    guard workspaceMode == ipad, next.matchedVirtual == ipad, let row = host.virtual,
          next.virtualWindowTarget(row, screen: ipad, fullScreen: true) == nil,
          next.virtualWindowTarget(row, screen: other, fullScreen: false) == other,
          host.calls == ["create"] else { throw ViewerError("Reconnected via an intermediate resolution") }
    await next.finish()
    settings.remember(.combined, extended: true)
    guard settings.startupMatch(local: main, destinationAvailable: true) == ipad else {
        throw ViewerError("Combined workspace lost its matched resolution")
    }
    settings.rememberLayout = false
    guard settings.startupMatch(local: ipad, destinationAvailable: true) == nil,
          ViewerOptions.saveScreens(settings, for: "remote", store: store),
          ViewerOptions.read("remote", store: store).screens.matchedVirtual == nil else {
        throw ViewerError("Remember layout opt-out retained an automatic match")
    }
    settings.rememberLayout = nil
    settings.remember(.single, extended: false)
    guard settings.matchedVirtual == nil else { throw ViewerError("Removed desktop retained its match") }
    settings.remember(.windows, extended: true)
    settings.seats = ["virtual": DeskSeat(monitor: "ipad", relative: .zero, fullScreen: true)]
    guard settings.startupMatch(local: ipad, destinationAvailable: true) == ipad else {
        throw ViewerError("Legacy full-screen seat ignored")
    }
    print("Direct virtual resolution on reconnect, workspace restore order, new monitors, presets and opt-out passed")
}

@MainActor private func checkStandaloneVirtual() async throws {
    let host = DisplayHost()
    let native = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let other = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    var snapshots = [[String]]()
    matcher.onDisplays = { snapshots.append($0.map(\.id)) }
    var workspace = [WorkspaceAction]()
    matcher.workspace = { action in workspace.append(action); return true }
    try await matcher.addVirtual(native, beside: "panel")
    guard let first = host.virtual, first.removableVirtual, !host.primary.removableVirtual,
          host.calls == ["create"], matcher.ownsExtension, matcher.manual == "panel",
          snapshots.last == ["panel", "virtual"], workspace == [.resume] else {
        throw ViewerError("Standalone add changed the stream or skipped workspace restoration")
    }
    var refused = false
    do { try await matcher.addVirtual(native, beside: "panel") }
    catch is ViewerError { refused = true }
    guard refused, host.calls == ["create"] else { throw ViewerError("Created duplicate virtual display") }
    matcher.choose("virtual")
    await matcher.waitForChanges()
    var confirmed = false
    matcher.onTransition = { if case .confirmed(let row) = $0 { confirmed = row?.id == "panel" } }
    try await matcher.removeVirtual(first, active: "virtual")
    guard host.calls == ["create", "virtual", "panel", "remove"], host.virtual == nil,
          confirmed, snapshots.last == ["panel"], !matcher.ownsExtension, matcher.manual == "panel",
          workspace == [.resume, .save] else { throw ViewerError("Active virtual removal did not return to physical") }
    try await matcher.addVirtual(native, beside: "panel")
    try await matcher.removeVirtual(first, active: "panel")
    guard host.calls.suffix(2) == ["create","remove"], workspace.suffix(2) == [.resume, .save] else {
        throw ViewerError("Removal disturbed the main video stream")
    }
    let leftover = try await host.configureVirtual(other, create: true)
    host.calls = []
    func deny(_ display: Host.Display) async throws {
        do { try await matcher.removeVirtual(display, active: "panel") }
        catch is ViewerError { return }
        throw ViewerError("Removed an ineligible screen")
    }
    try await deny(host.primary)
    try await deny(first)
    host.shared = true
    try await deny(leftover)
    host.shared = false
    guard host.calls.isEmpty, host.virtual != nil, !matcher.createdVirtual else {
        throw ViewerError("Adopted a shared, changed or pre-existing display")
    }
    try await matcher.removeVirtual(leftover, active: "panel")
    guard host.calls == ["remove"], host.virtual == nil else { throw ViewerError("Explicit leftover removal failed") }
    host.roundSize = true
    refused = false
    do { try await matcher.addVirtual(other, beside: "panel") }
    catch is ViewerError { refused = true }
    guard refused, host.virtual == nil else { throw ViewerError("Failed standalone creation leaked a display") }
    host.roundSize = false
    try await matcher.addVirtual(native, beside: "panel")
    await matcher.finish()
    guard host.virtual == nil else { throw ViewerError("Standalone display survived disconnect") }
    print("Standalone add, active and inactive removal, duplicate, shared, stale, workspace and disconnect checks passed")
}

@MainActor private func checkExtension() async throws {
    guard ExtensionTarget.preferredIndex(builtIn: [true, false, false], current: 1) == 2,
          ExtensionTarget.preferredIndex(builtIn: [true, false], current: 1) == 0,
          ExtensionTarget.preferredIndex(builtIn: [false, false], current: 0) == 1,
          ExtensionTarget.preferredIndex(builtIn: [true], current: 0) == 0 else {
        throw ViewerError("Incorrect destination for the extension window")
    }
    let host = DisplayHost()
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    let native = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let other = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
    matcher.choose("panel")
    await matcher.waitForChanges()
    let pair = try await matcher.extend(native, anchor: "panel")
    guard host.calls == ["create"], pair.map(\.id) == ["panel", "virtual"],
          DisplayGroup.videoLimit(for: pair, settings: .init(), includeVirtual: true) == 2304,
          DisplayGroup.videoLimit(for: pair, settings: .init(nativeStreams: true), includeVirtual: true) == nil,
          matcher.manual == "panel" else { throw ViewerError("Extension replaced the original stream") }
    await matcher.endExtension()
    guard host.calls == ["create", "remove"], host.virtual == nil else { throw ViewerError("Extension not removed") }

    _ = try await host.configureVirtual(other, create: true)
    host.calls = []
    _ = try await matcher.extend(native, anchor: "panel")
    await matcher.endExtension()
    guard let existing = host.virtual, other.matches(existing), host.calls.isEmpty else {
        throw ViewerError("Pre-existing virtual display was changed")
    }
    _ = try await host.configureVirtual(native, create: false)
    host.calls = []
    let restored = try await matcher.extend(other, anchor: "panel", followWindow: true)
    await matcher.endExtension()
    guard let row = restored.last, row.canRestore == true, native.matches(row), !matcher.canManage(row),
          !matcher.ownsExtension, host.calls.isEmpty else { throw ViewerError("Host-restored mode was overwritten") }
    host.virtual = nil
    func expectRefusal() async throws {
        do { _ = try await matcher.extend(native, anchor: "panel") }
        catch is ViewerError { return }
        throw ViewerError("Unsafe extension allowed")
    }
    host.shared = true
    try await expectRefusal()
    host.shared = false
    host.other = [host.primary]
    try await expectRefusal()
    host.other = []
    guard host.calls.isEmpty else { throw ViewerError("Wrong host was modified") }
    host.roundSize = true
    try await expectRefusal()
    await matcher.endExtension()
    guard host.virtual == nil else { throw ViewerError("Failed setup left a screen") }
    host.roundSize = false
    _ = try await matcher.extend(native, anchor: "panel")
    _ = try await host.configureVirtual(other, create: false)
    await matcher.endExtension()
    guard let changed = host.virtual, other.matches(changed) else { throw ViewerError("External change was removed") }
    host.virtual = nil
    _ = try await matcher.extend(native, anchor: "panel")
    host.shared = true
    await matcher.endExtension()
    guard host.virtual != nil, matcher.deferred else { throw ViewerError("Removed a shared screen") }
    host.shared = false
    await matcher.finish()
    guard host.virtual == nil else { throw ViewerError("Missing final cleanup") }
    print("Virtual extension, dock placement, identical displays, existing screens, failures and safe cleanup passed")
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

@MainActor private func checkMonitorSelection() async throws {
    let host = DisplayHost()
    let left = Host.Display(id: "left", primary: false, isVirtual: false, canRestore: false, name: "Studio Display",
                            width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160)
    var right = try JSONDecoder().decode(Host.Display.self, from: Data(#"{"id":"right","name":"Studio Display","width":1920,"height":1080,"pixelWidth":3840,"pixelHeight":2160}"#.utf8))
    guard right.title == left.title, right.label(3) != left.label(2) else { throw ViewerError("Monitor name decoding failed") }
    right.name = "  "
    guard right.title == "Display" else { throw ViewerError("Missing monitor name fallback") }
    host.other = [left, right]
    let status = try await host.status()
    let rows = status.displays
    guard try status.selectedDisplay(preferred: right.id) == right.id,
          try status.selectedDisplay(preferred: "missing") == host.primary.id else {
        throw ViewerError("Incorrect startup display")
    }
    let bounds = CGSize(width: 330, height: 130)
    let origins = ["left": CGPoint(x: -1920,y: 0), "right": CGPoint(x: 0,y: -1080), "panel": CGPoint.zero]
    let map = DisplayMap.frames(rows, in: bounds, origins: origins, saved: [:])
    guard map.count == 3, map[1].maxX < map[0].minX, map[2].maxY < map[0].minY,
          map.allSatisfy({ CGRect(origin:.zero, size:bounds).contains($0) }) else {
        throw ViewerError("Remote display arrangement failed")
    }
    let suite = "test.display." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    var request = AudioLease(sessionID: "viewer", grab: true, probe: true)
    request.layout = true
    store.set("approved", forKey: "allowedAudioViewer")
    guard !request.mayShareLayout(with: "approved", store: store) else { throw ViewerError("Missing layout consent") }
    store.set("approved", forKey: "allowedLayoutViewer")
    guard request.mayShareLayout(with: "approved", store: store),
          !request.mayShareLayout(with: "other", store: store) else { throw ViewerError("Arrangement peer mismatch") }
    request.origins = origins
    let payload = try JSONEncoder().encode(request)
    guard payload.count <= 1400, try JSONDecoder().decode(AudioLease.self, from: payload) == request,
          !request.mayShareLayout(with: "approved", store: store) else { throw ViewerError("Layout packet failed") }
    let preference = DisplaySettings(preferred: "right", positions: ["right": CGPoint(x: 0, y: 1)])
    guard ViewerOptions.saveScreens(preference, for: "one", store: store) else { throw ViewerError("Display save failed") }
    ViewerOptions.savePlayback(.smooth, for: "one", store: store)
    let saved = ViewerOptions.read("one", store: store).screens
    let manual = DisplayMap.frames(rows, in: bounds, origins: [:], saved: saved.positions)
    guard saved == preference, manual[2].minX == 0, manual[2].maxY == bounds.height,
          ViewerOptions.read("two", store: store).screens == DisplaySettings(),
          ViewerOptions.saveScreens(DisplaySettings(), for: "one", store: store),
          ViewerOptions.read("one", store: store).mode == .smooth else { throw ViewerError("Per-host display preference lost") }

    let readout = VideoReadout()
    let matcher = DisplayMatcher(api: host, session: "viewer", original: host.primary.id)
    readout.displays = rows
    readout.activeDisplay = host.primary.id
    readout.chooseDisplay = { matcher.choose($0) }
    matcher.onSelection = { [weak readout] in readout?.activeDisplay = $0 }
    let flags: NSEvent.ModifierFlags = [.control, .command]
    guard !readout.displayShortcut(20, flags: [.control,.command,.option,.shift], repeated: false),
          !readout.displayShortcut(21, flags: flags, repeated: false),
          readout.displayShortcut(19, flags: flags, repeated: true), matcher.manual == nil else {
        throw ViewerError("Unrelated shortcuts or key repeat selected a screen")
    }
    for (code, id) in [(19,"left"),(20,"right"),(29,"panel")] {
        host.calls = []
        guard readout.displayShortcut(UInt16(code), flags: flags, repeated: false) else { throw ViewerError("Shortcut lost") }
        await matcher.waitForChanges()
        guard host.calls == [id], readout.activeDisplay == id else { throw ViewerError("Unexpected intermediate display") }
    }
    matcher.choose("right")
    await matcher.waitForChanges()
    host.other = [left]
    matcher.refreshTopology(try await host.status().displays, active: readout.activeDisplay)
    await matcher.waitForChanges()
    guard readout.activeDisplay == "panel", matcher.manual == nil else { throw ViewerError("Unplug recovery failed") }

    for controlSize in [ControlSize.regular, .small, .mini] {
        for count in 2...(controlSize == .regular ? 4 : 3) {
            let slots = MonitorSlots(size: controlSize, count: count)
            let used = CGFloat(count) * slots.icon + CGFloat(count - 1) * slots.gap + slots.arrow + slots.label
            guard used <= slots.width, slots.gap >= 2, slots.icon >= 19,
                  controlSize == .mini || (used == slots.width && slots.label >= 50) else {
                throw ViewerError("Numbered monitor spacing or resolution width failed")
            }
        }
        var widths = Set<CGFloat>()
        for row in rows {
            readout.activeDisplay = row.id
            let strip = NSHostingView(rootView: DisplayStrip(readout: readout, resolution: row.pixelSize!, kind: .physical)
                .controlSize(controlSize))
            widths.insert(strip.fittingSize.width)
        }
        guard widths.count == 1 else { throw ViewerError("Toolbar resized when changing monitors") }
    }
    readout.reset()
    guard readout.activeDisplay == nil, readout.displays.isEmpty, readout.chooseDisplay == nil else {
        throw ViewerError("Display state persisted after disconnect")
    }
    print("Three monitors, equal resolutions, screen coordinates, per-host defaults, shortcuts, direct switching and unplug recovery passed")
}

@MainActor private func checkDisplayGroup() throws {
    func row(_ id: String) -> Host.Display {
        Host.Display(id: id, primary: id == "a", isVirtual: id == "virtual", canRestore: false,
                     width: 1600, height: 900, pixelWidth: 3200, pixelHeight: 1800)
    }
    let rows = [row("a"), row("b"), row("c")]
    let pair = Array(rows.prefix(2))
    let limit = DisplayGroup.videoLimit(for: pair, settings: .init())
    let native = DisplaySettings(nativeStreams: true)
    let offer = Offer(sdp: "test", displayID: "a", clientId: "test")
    let original = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any]
    var scaled = offer
    scaled.maxWidth = limit
    scaled.maxHeight = limit
    let offerBounds = try JSONSerialization.jsonObject(with: JSONEncoder().encode(scaled)) as? [String: Any]
    guard limit == 2304, original?["maxWidth"] == nil, original?["maxHeight"] == nil,
          offerBounds?["maxWidth"] as? Int == 2304, offerBounds?["maxHeight"] as? Int == 2304,
          offerBounds?["fps"] as? Int == 60,
          DisplayGroup.videoLimit(for: rows, settings: native) == nil,
          DisplayGroup.videoLimit(for: [row("a"), row("virtual")], settings: .init()) == nil,
          let triple = DisplayGroup.videoLimit(for: rows, settings: .init()), triple < 2304 else {
        throw ViewerError("Invalid simultaneous video limits or single-display offer")
    }
    guard DisplayGroup.anchor(in: rows, active: "b") == "b",
          DisplayGroup.anchor(in: rows + [row("virtual")], active: "virtual") == "a",
          DisplayGroup.anchor(in: [row("a"),row("virtual")], active: "a") == nil,
          DisplayGroup.anchor(in: [row("a"),row("a")], active: nil) == nil else {
        throw ViewerError("Invalid multi-display selection")
    }
    let origins = ["a": CGPoint.zero, "b": CGPoint(x: -1600, y: 0), "c": CGPoint(x: 0, y: -900)]
    let canvas = DisplayCanvas(rows, origins: origins, saved: [:])
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    guard canvas.size == CGSize(width: 3200, height: 1800),
          canvas.frame("b", in: bounds) == CGRect(x: 0, y: 300, width: 400, height: 225),
          canvas.frame("c", in: bounds) == CGRect(x: 400, y: 75, width: 400, height: 225),
          canvas.frame("unknown", in: bounds) == .zero else { throw ViewerError("Incorrect combined desktop") }
    let saved = DisplayCanvas(rows, origins: [:], saved: ["a": .zero, "b": .zero, "c": .zero])
    guard saved.frames.count == 3, Set(saved.frames.values.map(\.midX)).count == 3 else {
        throw ViewerError("Overlapping screens obscured part of the desktop")
    }
    for count in 2...4 {
        let area = CGRect(x: -1500, y: 30, width: 1500, height: 950)
        let cells = DisplayGroup.grid(count, in: area)
        guard cells.count == count, cells.allSatisfy({ area.contains($0) && $0.width >= SessionTitleBar.minimumWidth }),
              cells.allSatisfy({ cell in cells.filter { $0.intersects(cell) }.count == 1 }) else {
            throw ViewerError("Separate viewer windows overlap or leave the screen")
        }
    }
    let readout = VideoReadout()
    readout.layout = .combined
    readout.streamCount = 2
    readout.preparing = true
    readout.selectLayout = { _ in }
    readout.reset()
    guard readout.layout == .single, readout.selectLayout == nil, readout.streamCount == 1,
          !readout.preparing else { throw ViewerError("Display group survived disconnection") }
    print("Combined layout, negative coordinates, mirrored screens, physical anchors, tiling and cleanup passed")
}

private func checkCrossDisplayDrag() throws {
    let source = CGRect(x: 0, y: 0, width: 1440, height: 900)
    for destination in [CGRect(x: -1920,y: -100,width: 1920,height: 1080),
                        CGRect(x: 0,y: -1080,width: 1920,height: 1080),
                        CGRect(x: 1440,y: 0,width: 1280,height: 720)] {
        let displays = [source, destination]
        var state = DisplayDragState()
        let a = CGPoint(x: 700,y: 22), b = CGPoint(x: destination.midX,y: destination.midY)
        guard state.update(.mouseMoved, at: b, displays: displays).0 == .mouseMoved,
              state.update(.leftMouseDown, at: a, displays: displays).0 == .leftMouseDown,
              state.update(.mouseMoved, at: b, displays: displays).0 == .leftMouseDragged,
              state.update(.leftMouseUp, at: a, displays: displays).1 == b,
              state.update(.mouseMoved, at: b, displays: displays).0 == .mouseMoved else {
            throw ViewerError("Wrong cross-display drop point")
        }
        _ = state.update(.leftMouseDown, at: a, displays: displays)
        _ = state.update(.mouseMoved, at: b, displays: displays)
        _ = state.update(.leftMouseDragged, at: a, displays: displays)
        guard state.update(.leftMouseUp, at: a, displays: displays).1 == a else {
            throw ViewerError("Drag did not return to starting screen")
        }
    }
    print("Side-by-side, stacked, offset and returning drags passed")
}

@MainActor private func checkWorkspace() async throws {
    let host = DisplayHost()
    let mode = try ScreenMode(size: host.primary.logicalSize, scale: 2)
    let matcher = DisplayMatcher(api: host, session: "viewer", original: "panel")
    var actions: [WorkspaceAction] = []
    matcher.workspace = { action in
        guard host.virtual != nil else { return false }
        actions.append(action)
        return true
    }
    matcher.choose("panel")
    await matcher.waitForChanges()
    let rows = try await matcher.extend(mode, anchor: "panel")
    matcher.choose("virtual")
    await matcher.waitForChanges()
    matcher.choose("panel")
    await matcher.waitForChanges()
    _ = try await matcher.extend(mode, anchor: "panel")
    guard matcher.ownsExtension, host.calls == ["create", "virtual", "panel"], actions == [.resume] else {
        throw ViewerError("Reopening a parked screen replaced the workspace")
    }
    await matcher.finish()
    guard host.virtual == nil, actions == [.resume, .save], host.calls.last == "remove" else {
        throw ViewerError("Missing workspace save before disconnect")
    }
    let other = DisplayMatcher(api: host, session: "viewer", original: "panel")
    other.workspace = matcher.workspace
    other.restoreWindows = false
    other.keepVirtual = false
    other.choose("panel")
    await other.waitForChanges()
    _ = try await other.extend(mode, anchor: "panel")
    other.choose("virtual")
    await other.waitForChanges()
    other.choose("panel")
    await other.waitForChanges()
    guard !other.ownsExtension, host.virtual == nil, actions.suffix(2) == [.start, .discard] else {
        throw ViewerError("Disabled workspace preferences were ignored")
    }
    // Another viewer can join while the companion moves the windows.
    // Never remove a screen on the strength of the earlier ownership check.
    let shared = DisplayMatcher(api: host, session: "viewer", original: "panel")
    shared.workspace = { action in
        if action == .save { host.shared = true }
        return true
    }
    shared.choose("panel")
    await shared.waitForChanges()
    _ = try await shared.extend(mode, anchor: "panel")
    await shared.endExtension()
    guard shared.deferred, host.virtual != nil else { throw ViewerError("New viewer lost its display during save") }
    host.shared = false
    await shared.finish()
    guard host.virtual == nil else { throw ViewerError("Deferred workspace cleanup did not retry") }

    let late = DisplayMatcher(api: host, session: "viewer", original: "panel")
    var attempts = [WorkspaceAction]()
    var feedback: String?
    late.workspace = { action in attempts.append(action); return action == .adopt }
    late.workspaceResult = { feedback = $0 }
    late.choose("panel")
    await late.waitForChanges()
    _ = try await late.extend(mode, anchor: "panel")
    _ = try await late.extend(mode, anchor: "panel")
    await late.finish()
    guard feedback?.contains("confirm") == true, attempts == [.resume, .adopt, .save],
          host.virtual == nil else { throw ViewerError("Late companion or failed save not handled") }
    let legacy = DisplayMatcher(api: host, session: "viewer", original: "panel")
    legacy.workspace = { _ in false }
    legacy.choose("panel")
    await legacy.waitForChanges()
    _ = try await legacy.extend(mode, anchor: "panel")
    guard legacy.ownsExtension else { throw ViewerError("Missing companion blocked extension") }
    legacy.choose(nil)
    await legacy.waitForChanges()
    guard !legacy.ownsExtension, host.virtual == nil else { throw ViewerError("Automatic retained the extension") }
    var request = AudioLease(sessionID: "viewer", grab: true, probe: true)
    request.layout = true
    request.workspace = .resume
    func status(_ ids: [String], local: Bool = true) -> Host {
        Host(platform: "macos", sessions: ids.map { .init(id: $0) }, sameDevice: local,
             screenRecording: true, accessibility: true, displays: rows)
    }
    guard request.authorizesWorkspace(status(["viewer"])), !request.authorizesWorkspace(status(["viewer", "other"])),
          !request.authorizesWorkspace(status(["other"])), !request.authorizesWorkspace(status(["viewer"], local: false)),
          try JSONDecoder().decode(AudioLease.self, from: JSONEncoder().encode(request)) == request else {
        throw ViewerError("Workspace authorization accepted an unrelated session")
    }
    let membership = AudioLease.membership(["a","b"])!
    var audio = AudioLease(sessionID: membership, grab: true)
    audio.groupAudio = true
    guard audio.matchesAudio(status(["b","a"])), !audio.matchesAudio(status(["a","c"])),
          !audio.matchesAudio(status(["a","b","c"])), !audio.matchesAudio(status(["a","b"], local: false)),
          !audio.matches(status([membership])), AudioLease.membership(["a","a"]) == nil else {
        throw ViewerError("Group audio ownership mismatch")
    }
    let suite = "test.workspace." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    store.set("approved", forKey: "allowedAudioViewer")
    store.set(true, forKey: "manageHostWindows")
    let legacyAccess = CompanionPermissions(store: store)
    guard legacyAccess.audio && legacyAccess.windows && !legacyAccess.group && !legacyAccess.layout else {
        throw ViewerError("Legacy grants expanded")
    }
    var next = CompanionPermissions(peer: "new")
    next.windows = true
    next.save(store: store)
    guard CompanionPermissions(store: store) == next, !next.audio else { throw ViewerError("Access coupled") }
    let seat = DeskSeat(monitor: "left", relative: CGRect(x: -3, y: 4, width: 1.5, height: 0.8), fullScreen: false)
    let area = CGRect(x: -1600, y: 20, width: 1600, height: 850)
    guard let frame = seat.frame(in: area, minimum: CGSize(width: 500, height: 220)), area.contains(frame),
          WorkspaceWindows.Result.matches(frame.offsetBy(dx: 2, dy: -2), frame),
          !WorkspaceWindows.Result.matches(frame.offsetBy(dx: 4, dy: 0), frame) else { throw ViewerError("Placement") }
    let legacyPair = DisplaySettings(lastLayout: .windows)
    let desk = DisplaySettings(lastLayout: .windows, displayIDs: ["panel", "other"], seats: ["panel": seat])
    func extra(_ id: String) -> Host.Display {
        .init(id: id, primary: false, isVirtual: false, canRestore: nil, width: 100, height: 100,
              pixelWidth: 200, pixelHeight: 200)
    }
    guard legacyPair.resume(for: [extra("other"), host.primary, extra("third")]) == nil,
          desk.resume(for: [extra("other"), host.primary]) == .windows,
          desk.resume(for: [extra("other"), host.primary, extra("third")]) == nil,
          desk.resume(for: [extra("third"), host.primary]) == nil else { throw ViewerError("Unexpected displays") }
    var options = try JSONDecoder().decode(DisplaySettings.self, from: Data(#"{"positions":{}}"#.utf8))
    guard options.keepVirtual != false, options.restoreWindows != false, options.rememberLayout != false else {
        throw ViewerError("Legacy settings did not pick up workspace defaults")
    }
    for layout in [DisplayLayout.combined, .windows] {
        options.remember(layout, extended: true)
        guard ViewerOptions.saveScreens(options, for: "a", store: store),
              ViewerOptions.read("a", store: store).screens.resume(for: [host.primary]) == layout,
              options.resume(for: [host.primary, host.primary]) == nil,
              ViewerOptions.read("b", store: store).screens.resume(for: rows) == nil else {
            throw ViewerError("Extension layout leaked across hosts or display types")
        }
        options.remember(layout, extended: false)
        guard options.resume(for: [host.primary, host.primary]) == layout, options.resume(for: rows) == nil else {
            throw ViewerError("Physical layout created a virtual display")
        }
    }
    options.keepVirtual = false
    options.restoreWindows = false
    options.rememberLayout = false
    options.remember(.combined, extended: true)
    guard options.lastLayout == nil, options.lastExtended == nil,
          ViewerOptions.saveScreens(options, for: "a", store: store),
          ViewerOptions.read("a", store: store).screens == options else { throw ViewerError("Workspace opt-out lost") }
    print("Workspace defaults, isolation, stream reuse, save order, opt-out and session authorization passed")
}
