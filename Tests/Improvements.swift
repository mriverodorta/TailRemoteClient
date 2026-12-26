@testable import TailRoveCore
import SwiftUI

func checkSignalingPrivacy() throws {
    let tail = SignalingClient.configuration(lan: false)
    let lan = SignalingClient.configuration(lan: true)
    guard tail.httpCookieStorage == nil, !tail.httpShouldSetCookies,
          let jar = lan.httpCookieStorage, jar !== SignalingClient.configuration(lan: true).httpCookieStorage,
          lan.urlCredentialStorage == nil, tail.urlCredentialStorage == nil,
          lan.urlCache == nil, tail.urlCache == nil,
          tail.requestCachePolicy == .reloadIgnoringLocalCacheData, lan.requestCachePolicy == .reloadIgnoringLocalCacheData,
          try SignalingClient.checkedID("ABC-xyz_123") == "ABC-xyz_123" else {
        throw ViewerError("Unexpected signaling storage policy")
    }
    for id in ["", "a/b", ".", "..", "a\n", "a b", "a?b", "Ø", String(repeating: "a", count: 129)] {
        guard (try? SignalingClient.checkedID(id)) == nil else { throw ViewerError("Invalid identifier accepted") }
    }
    print("Fresh signaling, isolated LAN cookies and strict session identifiers passed")
}

private actor ProbeCount {
    var active = 0
    var peak = 0
    func check() async -> Bool {
        active += 1
        peak = max(peak, active)
        try? await Task.sleep(for: .milliseconds(20))
        active -= 1
        return true
    }
}

@MainActor func checkImprovements() async throws {
    try await checkNativeFeatures()
    try await checkTransferHTTP()
    try checkAdaptiveViewer()
    try await checkAuditFixes()
    try checkSpaceSwipes()
    try checkReleaseFeed()
    let suite = "test.viewer." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let address = "https://studio.example.ts.net:7443"
    let key = ViewerOptions.key(address)
    let safe: [String: Any] = ["policy": "Tailscale only", "clipboardToRemote": false,
                               "clipboardFromRemote": false, "mode": "Unknown", "future": [1,2]]
    store.set(try JSONSerialization.data(withJSONObject: safe), forKey: key)
    var options = ViewerOptions.read(address, store: store)
    guard !options.clipboardFromRemote, !options.clipboardToRemote, options.policy == .tail else {
        throw ViewerError("Unknown playback value changed privacy")
    }
    guard options.allowHDR else { throw ViewerError("Older preferences disabled HDR") }
    options.allowHDR = false
    options.matchDisplay = false
    options.save(address, store: store)
    guard !ViewerOptions.read(address, store: store).allowHDR, ViewerOptions.read(store: store).allowHDR else {
        throw ViewerError("Per-computer HDR setting leaked into defaults")
    }
    let record = try JSONSerialization.jsonObject(with: store.data(forKey: key)!) as! [String: Any]
    guard record["future"] as? [Int] == [1,2], record["mode"] as? String == "Unknown" else {
        throw ViewerError("Future preferences lost on edit")
    }
    for broken in [Data("{".utf8), Data(#"{"clipboardToRemote":1}"#.utf8)] {
        store.set(broken, forKey: key)
        ViewerOptions.savePlayback(.smooth, for: address, store: store)
        let value = ViewerOptions.read(address, store: store)
        guard ViewerOptions.needsReview(address, store: store), !value.clipboardToRemote,
              !value.clipboardFromRemote, value.policy == .tail, store.data(forKey: key) == broken else {
            throw ViewerError("Damaged record overwritten or permissions relaxed")
        }
        ViewerOptions.repair(address, store: store)
        guard !ViewerOptions.needsReview(address, store: store),
              ViewerOptions.read(address, store: store).policy == .tail else { throw ViewerError("Review failed") }
    }
    let screenKey = ViewerOptions.key("futureScreen")
    for consent: Any in [false, "invalid", NSNull()] {
        let raw: [String: Any] = ["screens": ["lastLayout": "unknown", "positions": 7,
            "restoreWindows": consent, "keepVirtual": false, "custom": 42] as [String: Any]]
        store.set(try JSONSerialization.data(withJSONObject: raw), forKey: screenKey)
        var value = ViewerOptions.read("futureScreen", store: store).screens
        guard value.restoreWindows == false && value.keepVirtual == false else { throw ViewerError("Consent lost") }
        value.preferred = "primary"
        guard ViewerOptions.saveScreens(value, for: "futureScreen", store: store),
              let saved = try JSONSerialization.jsonObject(with: store.data(forKey: screenKey)!) as? [String: Any],
              let nested = saved["screens"] as? [String: Any], nested["custom"] as? Int == 42,
              nested["lastLayout"] as? String == "unknown", nested["positions"] as? Int == 7,
              ViewerOptions.read("futureScreen", store: store).screens == value else { throw ViewerError("Screen merge failed") }
    }
    var literal = CapturedKeyboard()
    literal.mapF20 = false
    guard literal.route(.keyDown, code: 90, flags: []) == .send([.init(code: 90, down: true, mods: 0)]),
          literal.route(.keyUp, code: 90, flags: []) == .send([.init(code: 90, down: false, mods: 0)]),
          Keyboard.keys[90] == "F20", !literal.hyper else { throw ViewerError("F20 remapped") }
    var adapt = StreamQuality()
    let busy = VideoPerformance(fps: 59, p95Gap: 22, displayedFPS: 36)
    let clear = VideoPerformance(fps: 59, p95Gap: 18, displayedFPS: 59)
    for _ in 0..<7 where adapt.change([busy], reduced: false) { throw ViewerError("Premature reduction") }
    guard adapt.change([busy], reduced: false), !adapt.change([], reduced: true) else { throw ViewerError("No pressure") }
    for _ in 0..<24 where adapt.change([clear], reduced: true) { throw ViewerError("Premature recovery") }
    guard adapt.change([clear], reduced: true) else { throw ViewerError("No quality recovery") }
    let markdown = GitHubRelease(version: "1.2.3", notes: "## New\n- **Display** [details](https://example.org)",
                                 size: 1, digest: "")
    guard markdown.summary == "New\nDisplay details" else { throw ViewerError("Release summary") }
    store.set(Data("{".utf8), forKey: ViewerOptions.defaultsKey)
    guard ViewerOptions.needsReview(store: store), !ViewerOptions.read(store: store).clipboardToRemote else {
        throw ViewerError("Unsafe global defaults")
    }
    print("Privacy, recovery, unknown settings, malformed records and future fields passed")

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var reads = 0
    let sync = ClipboardSync(board: board, read: {
        reads += 1
        try await Task.sleep(for: .milliseconds(60))
        return "second"
    }, write: { _ in })
    for replies: [UInt8] in [[65,66], [66,65]] {
        board.clearContents()
        sync.expectCopy()
        sync.expectCopy()
        for byte in replies { sync.receive(Data([18,0,1,0,0,0,byte])) }
        await sync.waitForPendingRead()
        guard board.string(forType: .string) == "second" else { throw ViewerError("Late copy won") }
    }
    guard reads == 2 else { throw ViewerError("Duplicate copy reads") }
    let root = try Receiver(clipboard: sync)
    let child = try Receiver(clipboard: sync, linked: true)
    defer { root.close() }
    for (from, to) in [(child, root), (root, child)] {
        board.clearContents()
        board.setString("unrelated", forType: .string)
        from.clipboard?.expectCopy()
        to.clipboard?.receive(Data([0x13]))
        guard to.clipboard?.localChange == nil else { throw ViewerError("Cross-window file leak") }
        from.clipboard?.allowDownload = false
        from.clipboard?.expectCopy()
        guard to.clipboard?.localChange == nil else { throw ViewerError("Disabled download leaked text") }
        sync.allowDownload = true
        board.clearContents()
        board.setString("replacement", forType: .string)
        guard to.clipboard?.localChange != nil else { throw ViewerError("Local change missed") }
    }
    root.clipboard?.expectCopy()
    root.clipboard?.receive(Data([0x15]))
    child.close()
    await sync.waitForPendingRead()
    guard board.string(forType: .string) == "second" else { throw ViewerError("Closing pane canceled copy") }
    for mode in 0..<4 {
        board.clearContents()
        sync.cancelCopy()
        sync.allowDownload = true
        sync.expectCopy(timeout: mode == 0 ? .milliseconds(30) : .seconds(1))
        sync.receive(Data([0x15]))
        try await Task.sleep(for: .milliseconds(10))
        if mode == 1 { sync.allowDownload = false }
        if mode == 2 { sync.cancelCopy() }
        if mode == 3 { sync.receive(Data([0x13])) }
        try await Task.sleep(for: .milliseconds(100))
        guard board.string(forType: .string) == nil else { throw ViewerError("Expired or revoked clipboard write") }
    }
    print("Overlapping copies, reversed delivery, deadlines, privacy, file exclusion and cancellation passed")

    for fps in [30.0, 60.0] {
        for jitter in [0.0, 0.01, 0.04] {
            for start in PlaybackMode.allCases {
                for end in PlaybackMode.allCases {
                    var timing = FramePacing()
                    var last = 0.0
                    for i in 0..<150 {
                        let now = Double(i) / fps
                        let due = timing.schedule(source: now, now: now, mode: i < 10 ? start : end, jitter: jitter)
                        guard i == 0 || (due - last <= 2 / fps && due - last > 0.75 / fps) else {
                            throw ViewerError("Playback transition discontinuity \(start) to \(end)")
                        }
                        last = due
                    }
                }
            }
        }
    }
    // Reproduce periodic network pauses with catch-up bursts. The reported
    // packet jitter stays low, as observed during real 60 FPS playback.
    for fps in [30, 60] {
        for mode in PlaybackMode.allCases {
            var pacing = FramePacing()
            var arrival = 0.0, due = 0.0, worst = 0.0
            let cap: Double = mode == .smooth ? 0.115 : mode == .balanced ? 0.050 : 0
            for i in 0..<(fps * 15) {
                let source = Double(i) / Double(fps)
                let pause = i < fps * 6 && i % (fps / 2) == 0 && i > 0
                arrival = max(arrival + 0.006, source + (pause ? 0.085 : 0))
                let next = pacing.schedule(source: source, now: arrival, mode: mode, jitter: 0.006)
                guard next >= arrival, next >= due, next - arrival <= cap + 0.00001 else {
                    throw ViewerError("Invalid presentation deadline during burst")
                }
                if i > 2 * fps && i < 6 * fps { worst = max(worst, next - due) }
                due = next
            }
            let period = 1 / Double(fps)
            guard mode == .interactive || worst < period + (mode == .smooth ? 0.006 : 0.045),
                  due - arrival < (mode == .smooth ? 0.035 : 0.003) else {
                throw ViewerError("Failed to absorb repeating gaps or return to low latency")
            }
            let restarted = pacing.schedule(source: 0, now: 17, mode: mode, jitter: 0)
            guard abs(restarted - 17 - (mode == .smooth ? 0.033 : 0)) < 0.00001 else {
                throw ViewerError("Retained old delay after idle or restart")
            }
        }
    }
    // A long network pause followed by a batch with uneven RTP timestamps.
    // Do not let the second frame exhaust the reserve for the entire batch.
    for mode in [PlaybackMode.balanced, .smooth] {
        var burst = FramePacing()
        var steady = FramePacing()
        var timestamp = 0.0, arrival = 0.0
        var previous = burst.schedule(source: 0, now: 0, mode: mode, jitter: 0)
        for (index, pair) in [(17,185), (63,6), (3,8), (17,8), (69,8), (6,8)].enumerated() {
            timestamp += Double(pair.0) / 1000
            arrival += Double(pair.1) / 1000
            let due = burst.schedule(source: timestamp, now: arrival, mode: mode, jitter: 0.040)
            guard due - previous > 0.012, due >= arrival,
                  due - arrival <= (mode == .balanced ? 0.05001 : 0.11501) else {
                throw ViewerError("Multi-display catch-up collapsed a batch or exceeded the delay budget")
            }
            previous = due
            let now = Double(index) / 60
            let other = steady.schedule(source: now, now: now, mode: .balanced, jitter: 0)
            guard abs(now - other) < 0.00001 else { throw ViewerError("Sibling display lost its cadence") }
        }
    }
    let render = RenderMeter()
    render.configure(mode: .smooth, jitter: 0)
    _ = render.schedule(source: 0, now: 0)
    _ = render.schedule(source: 0.016, now: 0.003)
    guard let gaps = render.takeIntervals(), abs(gaps.1 - 16) <= 1.01,
          render.takeIntervals() == nil else { throw ViewerError("Wrong scheduled frame gaps") }
    var pressure = FramePacing()
    for frame in 0..<450 {
        let now = Double(frame) / 60
        if frame == 30 { pressure.rendererFull() }
        let delay = pressure.schedule(source: now, now: now, mode: .smooth, jitter: 0.05) - now
        if frame == 100 && delay > 0.084 || frame == 440 && delay < 0.099 {
            throw ViewerError("Renderer feedback did not reduce and restore Smooth buffering")
        }
    }
    print("Adaptive 30/60 FPS burst recovery, bounded delay, idle reset and scheduled gap checks passed")
    let sample = VideoSample(stream: "a", timestamp: 0, frames: 0, decodeSeconds: nil, displayed: 0)
    var next = VideoSample(stream: "a", timestamp: 1, frames: 60, decodeSeconds: 0.1, displayed: 0)
    var health = PresentationHealth()
    for _ in 0..<6 {
        guard health.check(next, since: sample, visible: false) == .wait else { throw ViewerError("Hidden frame stall") }
    }
    for i in 1...6 {
        let action = health.check(next, since: sample, visible: true)
        guard action == (i == 3 ? .flush : i == 6 ? .reconnect : .wait) else { throw ViewerError("Bad renderer recovery") }
    }
    next.displayed = 1
    guard health.check(next, since: sample, visible: true) == .recovered else { throw ViewerError("No recovery") }
    var quiet = StreamHealth()
    guard !quiet.check(nil, session: "x"), !quiet.check(nil, session: "x") else { throw ViewerError("Timeout broke idle desktop") }
    let line = VideoReadout()
    line.record(VideoPerformance(fps: 60), now: 10)
    line.record(VideoPerformance(fps: 30), now: 16)
    guard line.history.map(\.sampledAt) == [10,16] else { throw ViewerError("Chart lost elapsed time") }
    let audio = Receiver.AudioStats(streams: ["a": 15])
    guard audio.change(since: audio) == .quiet,
          Receiver.AudioStats().change(since: audio) == .unknown,
          Receiver.AudioStats(streams: ["b": 15]).change(since: audio) == .unknown,
          Receiver.AudioStats(streams: ["a": 1]).change(since: audio) == .unknown,
          Receiver.AudioStats(streams: ["a": 16]).change(since: audio) == .advancing else {
        throw ViewerError("Audio stream identity or counter reset ignored")
    }
    print("54 playback sequences, presentation recovery, idle status, elapsed history and audio counters passed")

    let cache = DiscoveryChecks(watchNetwork: false)
    let pending = Task {
        await cache.value("old") {
            try? await Task.sleep(for: .seconds(2))
            return .service(.confirmed)
        }
    }
    try await Task.sleep(for: .milliseconds(60))
    await cache.invalidate()
    guard case .invalidated = await pending.value else { throw ViewerError("Stale discovery returned") }
    let devices = try (0..<40).map { i in
        FoundComputer(name: "device\(i)", system: "", tail: try Endpoint("device\(i).example.ts.net"), direct: nil, nearby: false)
    }
    let count = ProbeCount()
    var sizes = [Int]()
    let peers = NetworkPeers(devices: devices)
    let found = await peers.listening(with: [], progress: { sizes.append($0.count) }) { _ in await count.check() }
    guard await count.peak <= 6, sizes.first == 1, sizes.last == 40, found == peers.merged(with: []) else {
        throw ViewerError("Discovery concurrency, order or incremental updates failed")
    }
    let windows = ViewerSessions()
    let a = Session(), b = Session()
    var heldDuringCleanup = false
    let closing = Task { @MainActor in
        heldDuringCleanup = windows.busy(address, except: b)
    }
    let released = windows.hold([address], owner: a, until: closing)
    guard windows.busy(address, except: b), !windows.busy(address, except: a) else { throw ViewerError("Closing alias lost") }
    guard windows.stop().contains(closing) else { throw ViewerError("Quit skipped pending display cleanup") }
    await released.value
    guard heldDuringCleanup else { throw ViewerError("Closing alias released before cleanup") }
    guard !windows.busy(address, except: b), !windows.inUse else { throw ViewerError("Closing alias retained") }
    print("Discovery generation, incremental results, six-probe limit and closing reservations passed")

    let bounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    let original = WindowScreen(id: 1, bounds: bounds, usable: bounds, virtual: false)
    let dock = WindowScreen(id: 1, bounds: bounds, usable: bounds.insetBy(dx: 0, dy: 40), virtual: false)
    guard dock.restoredFrame(bounds, from: original, resizable: true) == dock.usable else { throw ViewerError("Covered by Dock") }
    var barrier = DisplayBarrier(count: 4, display: nil)
    let now = ContinuousClock.now
    guard !barrier.ready(count: 4, size: bounds.size, now: now),
          !barrier.ready(count: 5, size: bounds.size, now: now),
          barrier.ready(count: 5, size: bounds.size, now: now + .milliseconds(150)) else {
        throw ViewerError("Input resumed before the next frame")
    }
    let current = Computer(id: 5, name: "New", address: address)
    let editor = Editor(profile: current, draftName: "Old", draftAddress: "old.example.ts.net") { _,_,_ in }
    guard editor.name == current.name, editor.address == current.address, NSHostingView(rootView: editor).fittingSize.width == 410 else {
        throw ViewerError("Editor used stale window values")
    }
    let header = NSHostingView(rootView: SettingsHeader(selection: .constant(.general)))
    let height = header.fittingSize.height
    for page in SettingsPage.allCases {
        header.rootView = SettingsHeader(selection: .constant(page))
        guard height > 0, header.fittingSize.height == height else { throw ViewerError("Settings tab header size changed") }
    }
    print("Dock movement, input barrier, SwiftUI editor and \(SettingsPage.allCases.count) Settings tabs passed")
}

private func checkReleaseFeed() throws {
    let base = URL(fileURLWithPath: "/Applications", isDirectory: true)
    let user = URL(fileURLWithPath: "/Users/test/Applications", isDirectory: true)
    for folder in [base, user] {
        for app in ["TailRove.app", "TailRemote Client.app"] {
            let running = folder.appendingPathComponent(app, isDirectory: true)
            guard ViewerUpdate.installation(running: running, directories: [base,user]) == running else {
                throw ViewerError("Lost installed app during migration")
            }
        }
    }
    for invalid in ["", "14..0", "14.-1", "a.14", "14.0.0.1", "0.1", "14.0.", "14.1-beta"] {
        guard ViewerUpdate.minimumSystem(invalid) == nil else { throw ViewerError("Invalid macOS requirement accepted") }
    }
    guard ViewerUpdate.minimumSystem("14")?.minorVersion == 0,
          ViewerUpdate.minimumSystem("14.1")?.minorVersion == 1,
          ViewerUpdate.minimumSystem("14.1.2")?.patchVersion == 2 else {
        throw ViewerError("Valid macOS requirement rejected")
    }
    print("Minimum macOS version validation passed")
    let other = URL(fileURLWithPath: "/tmp/TailRove.app", isDirectory: true)
    guard ViewerUpdate.installation(running: other, directories: [base,user]) != other,
          GitHubRelease.repository == "mriverodorta/TailRove",
          GitHubRelease.location("1.8.0").hasSuffix("/v1.8.0/TailRove-1.8.0-arm64.dmg") else {
        throw ViewerError("Unexpected install path or release channel")
    }
    func response(_ tag: String = "v1.10.0", draft: Bool = false, prerelease: Bool = false,
                  url: String = GitHubRelease.location("1.10.0"), size: Int = 3) throws -> GitHubRelease? {
        let json: [String: Any] = [
            "tag_name": tag, "draft": draft, "prerelease": prerelease, "body": "Sample notes",
            "assets": [["state": "uploaded", "browser_download_url": url, "size": size,
                        "digest": "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]]
        ]
        return try GitHubRelease.parse(JSONSerialization.data(withJSONObject: json), current: "1.9.0")
    }
    guard let release = try response(), release.version == "1.10.0", release.notes == "Sample notes",
          try response("v1.9.0") == nil, try response("v1.8.9") == nil, try response(draft: true) == nil,
          try response(prerelease: true) == nil, (try? response(url: "https://example.org/viewer.dmg")) == nil,
          (try? response(size: 70_000_000)) == nil, (try? response(size: 0)) == nil,
          (try? release.validate(Data("abd".utf8))) == nil else { throw ViewerError("Release feed checks failed") }
    try release.validate(Data("abc".utf8))
    for value in ["1", "1..0", "1.0.0-beta", "1.0.0/../", "-1.0.0", "1.2.03", "v1.0.0", "1.0.0.2"] {
        guard ReleaseVersion(value) == nil else { throw ViewerError("Invalid release version accepted") }
    }
    func candidate(_ name: String, draft: Bool = false, preview: Bool = true) -> [String: Any] {
        ["tag_name": "v" + name, "draft": draft, "prerelease": preview,
         "assets": [["state": "uploaded", "browser_download_url": GitHubRelease.location(name),
                     "size": 3, "digest": "sha256:" + release.digest]]]
    }
    let offers = [candidate("1.0.0-rc.10"), candidate("1.0.0-rc.2"), candidate("1.0.1-rc.11"),
                  candidate("1.0.0-rc.12", draft: true), candidate("1.0.0-rc.20", preview: false),
                  candidate("1.0.0"), candidate("1.0.0-beta")]
    let feed = try JSONSerialization.data(withJSONObject: offers)
    let final = try JSONSerialization.data(withJSONObject: offers + [candidate("1.0.0", preview: false)])
    guard try GitHubRelease.parse(feed, current: "1.0.0-rc.1")?.version == "1.0.0-rc.10",
          try GitHubRelease.parse(feed, current: "1.0.0-rc.10") == nil,
          try GitHubRelease.parse(final, current: "1.0.0-rc.10")?.version == "1.0.0",
          ReleaseVersion("1.0.0-rc.0") == nil, ReleaseVersion("1.0.0-rc.01") == nil,
          ReleaseVersion("1.0.0-rc.1-rc.2") == nil else { throw ViewerError("Candidate update selection failed") }
    func due(_ now: TimeInterval, checked: String? = "1.0.0-rc.2") -> Bool {
        ReleaseSchedule.due(current: "1.0.0-rc.2", checked: checked, last: 100, now: now)
    }
    guard due(100, checked: nil), due(101, checked: "1.0.0-rc.1"), due(99),
          !due(100), !due(86_499), due(86_500) else { throw ViewerError("Release schedule failed") }
    print("Candidate ordering, separate channels, transition to stable and release check schedule passed")
    print("Stable release ordering, draft exclusion, asset origin, size and checksum checks passed")
}

private func checkSpaceSwipes() throws {
    var swipe = SpaceSwipe()
    func send(_ phase: SpaceSwipe.Phase, _ distance: Double, axis: SpaceSwipe.Axis = .horizontal,
              velocity: Double = 0, eligible: Bool = true, now: Double = 1, reverse: Bool = false) -> SpaceSwipe.Result {
        swipe.route(.init(axis: axis, phase: phase, distance: distance, velocity: velocity),
                    now: now, eligible: eligible, reverse: reverse)
    }
    guard send(.changed, 0.3) == .pass, send(.ended, 0.5) == .pass,
          send(.began, 0, eligible: false) == .pass, send(.ended, 1) == .pass,
          send(.began, 0) == .consume, send(.changed, -0.4) == .consume,
          send(.ended, 0) == .send(.next), send(.ended, 0.5) == .pass,
          send(.began, 0) == .consume, send(.ended, 0.3) == .send(.previous),
          send(.began, 0) == .consume, send(.ended, 0.3, reverse: true) == .send(.next),
          send(.began, 0) == .consume, send(.ended, 0, velocity: -2) == .send(.next),
          send(.began, 0) == .consume, send(.ended, 0.01) == .consume,
          send(.began, 0) == .consume, send(.cancelled, -2) == .consume, send(.ended, -2) == .pass,
          send(.began, 0) == .consume, send(.ended, -1, now: 3) == .pass,
          send(.began, 0) == .consume, send(.changed, 0.9, eligible: false) == .consume,
          send(.ended, 0.8) == .consume, send(.began, 0) == .consume,
          send(.ended, .nan) == .consume, send(.began, 0, axis: .vertical) == .consume,
          send(.ended, 0.4, axis: .vertical) == .send(.overview),
          send(.began, 0, axis: .vertical) == .consume,
          send(.ended, -0.4, axis: .vertical) == .send(.windows),
          SpaceAction.shortcut(123, modifiers: 2) == .previous,
          SpaceAction.shortcut(124, modifiers: 18) == .next,
          SpaceAction.shortcut(125, modifiers: 2) == .windows,
          SpaceAction.shortcut(126, modifiers: 2) == .overview,
          SpaceAction.shortcut(124, modifiers: 10) == nil,
          SpaceAction.shortcut(124, modifiers: 0) == nil,
          SpaceAction.shortcut(12, modifiers: 2) == nil else {
        throw ViewerError("Space swipe direction, cancellation, shortcut or routing failure")
    }
    for action in SpaceAction.allCases where NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) == nil {
        throw ViewerError("Missing Space action icon: " + action.symbol)
    }
    print("Space swipes, Mission Control, App Exposé, mouse shortcuts, cancellation and expiry passed")
}

@MainActor private func checkNativeFeatures() async throws {
    let future = Data(#"""
    {"platform":"macos","update":[],"wakeablePeers":false,"displays":[
      {"id":"main","primary":true,"hdr":{"format":"future"},"refreshRate":"auto","modes":{}},
      {"id":"other","isVirtual":false,"hdr":true,"refreshRate":120,"modes":[[1440,900,2],[1440,900,2],[10,12,1],[1280,800,3]]}
    ]}
    """#.utf8)
    let host = try JSONDecoder().decode(Host.self, from: future)
    guard try host.selectedDisplay() == "main", host.displays[0].hdr == nil, host.displays[0].refreshRate == nil,
          host.displays[0].physicalModes.isEmpty, host.displays[1].physicalModes.count == 1,
          host.wakeablePeers?.peers.isEmpty == true else { throw ViewerError("Optional host capability decoding") }
    let known = try JSONDecoder().decode(Host.self, from: Data(#"{"displays":[],"wakeablePeers":[{"name":"Office","id":"id","mac":"fixture","broadcast":"fixture"}]}"#.utf8))
    guard known.wakeablePeers?.peers.first?.name == "Office" else { throw ViewerError("Missing wake target") }
    let decoder = JSONDecoder()
    for (path, label) in [("direct","Direct"), ("peer-relay","Peer relay"), ("relay:abc","DERP relay"), ("","")] {
        let stats = try decoder.decode(EncoderStats.self, from: JSONEncoder().encode(["networkPath": path]))
        guard stats.route ?? "" == label else { throw ViewerError("Incorrect network path") }
    }
    var options = ViewerOptions()
    let suite = "test.native." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    guard !options.fileTransfers, !options.richPaste,
          options.target(local: 120, remote: nil, multiple: false) == .legacy,
          options.target(local: 120, remote: 120, multiple: true) == .legacy,
          options.virtualRate(local: 120) == 120, options.virtualRate(local: 60) == 60 else {
        throw ViewerError("Default profiles and transfer privacy")
    }
    for fps in StreamTarget.rates {
        guard options.target(local: fps, remote: 120, multiple: false).fps == fps else { throw ViewerError("Unsupported automatic FPS") }
        var pacing = FramePacing()
        pacing.rate(fps)
        var last = -1.0
        for i in 0..<240 {
            let source = Double(i) / Double(fps)
            let now = max(source, (i >= 50 && i < 80) ? 50 / Double(fps) + 0.09 : source)
            if i == 40 { pacing.rendererFull() }
            let due = pacing.schedule(source: source, now: now, mode: .smooth, jitter: 0.08)
            guard due >= now, due > last, due <= now + FramePacing.maxDelay + 0.00001 else {
                throw ViewerError("Frame scheduling outside bounds at \(fps) FPS")
            }
            last = due
        }
    }
    for (profile, fps, cap) in [(VideoProfile.saver,30,5), (.balanced,60,15), (.high,60,25), (.ultra,120,50), (.custom,90,37)] {
        options.videoProfile = profile
        options.customFPS = 90
        options.bitrateCap = 37
        options.richPaste = true
        options.fileTransfers = true
        options.extraButtons = false
        options.virtualHz = 120
        options.backgroundVideo = false
        options.save("office", store: store)
        let read = ViewerOptions.read("office", store: store)
        guard read == options, !ViewerOptions.read(store: store).fileTransfers,
              read.target(local: 60, remote: 60, multiple: false) == StreamTarget(fps: fps, maxBitrateMbps: cap)
        else { throw ViewerError("Profile or privacy override lost") }
    }
    let base = StreamTarget(fps: 120, maxBitrateMbps: 40)
    let clear = VideoPerformance(decodeMS: 3, fps: 60, jitterMS: 1, loss: 0, displayedFPS: 60)
    for sample in [VideoPerformance(fps: 60, loss: 8), VideoPerformance(fps: 60, jitterMS: 60),
                   VideoPerformance(decodeMS: 15, fps: 60), VideoPerformance(fps: 60, displayedFPS: 30),
                   VideoPerformance(fps: 60, rttMS: 200)] {
        var governor = StreamGovernor()
        func advance(_ value: VideoPerformance, visible: Bool = true) -> StreamTarget {
            governor.next(base: base, sample: value, visible: visible, background: true, automatic: true)
        }
        _ = advance(VideoPerformance(fps: 60, rttMS: 5))
        for _ in 0..<4 where advance(sample) != base { throw ViewerError("Transient pressure changed stream") }
        guard advance(sample) != base else { throw ViewerError("Sustained pressure ignored") }
        for _ in 0..<30 { _ = advance(clear) }
        guard advance(clear) == base, advance(clear, visible: false) == base,
              advance(clear, visible: false) == StreamTarget(fps: 30, maxBitrateMbps: 3),
              advance(clear) == base else { throw ViewerError("Rate recovery or background restoration") }
    }
    var quality = StreamQuality()
    for n in 1...30 {
        guard !quality.change([VideoPerformance(sampledAt: Double(n), fps: 60, displayedFPS: 0)], reduced: false),
              !quality.change([VideoPerformance(sampledAt: Double(n), fps: 60, displayedFPS: 10)], reduced: false)
        else { throw ViewerError("Hidden, blocked or stale measurements reduced quality") }
    }
    let channel = ClipboardChannel(nil)
    var ends = 0
    channel.onEnd = { _ in ends += 1 }
    for message in ["session-replaced", "direction-switched", "session-locked", "unrelated"] {
        channel.receive(Data(message.utf8), binary: false)
    }
    channel.receive(Data([0x11, 4]) + Data("text".utf8), binary: true)
    channel.receive(Data([0x11, 9, 0]), binary: true)
    let accent = "e\u{301}"
    guard Wire.text(accent) == Data([7,3,0,101,204,129]),
          Wire.text("") == nil, Wire.text(String(repeating: "x", count: 65536)) == nil,
          ends == 3, channel.cursor == "text",
          DesktopView.mouseButton(3, extended: true) == 3, DesktopView.mouseButton(4, extended: true) == 4,
          DesktopView.mouseButton(3, extended: false) == nil, DesktopView.mouseButton(5, extended: true) == nil,
          Wire.magnify(Point(x: 256, y: 10), phase: 1, amount: 0.5) == Data([8,1,1,0,1,10,0,0,0,0,63])
    else { throw ViewerError("Remote control frame interpretation") }
    #if PUBLIC_RELEASE
    guard UpdateCenter.publicChannel else { throw ViewerError("Public update checks unavailable") }
    #else
    guard !UpdateCenter.publicChannel else { throw ViewerError("Development viewer is checking public releases") }
    #endif
    print("Host capability isolation, modes, Wake peers, routes, video profiles, pacing, independent adaptation, takeover, input and update channels passed")
    try await checkFileTransfers()
}

@MainActor private func checkFileTransfers() async throws {
    let token = UUID().uuidString
    let packet = Data([19,1,0,9,0,0,0,0,0,0,0,36,0]) + Data(token.utf8) + Data([5,0]) + Data("a.txt".utf8)
    guard RemoteFile.decode(packet) == [RemoteFile(name: "a.txt", token: token, size: 9)],
          RemoteFile.decode(packet.dropLast()) == nil, RemoteFile.decode(packet + Data([0])) == nil,
          RemoteFile.decode(packet.dropLast(5) + Data("../ab".utf8)) == nil,
          !RemoteFile.safe("foo:bar"), !RemoteFile.safe(".hidden"), !RemoteFile.safe("a\nb")
    else { throw ViewerError("Download metadata validation") }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("TailRove-test-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let nested = root.appendingPathComponent("A folder")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let file = nested.appendingPathComponent("a %.txt")
    try packet.write(to: file)
    try packet.write(to: nested.appendingPathComponent(".hidden"))
    let batch = try SendItem.collect([root])
    guard batch.count == 3, batch.last?.size == Int64(packet.count),
          Set(batch.map(\.identifier)).count == 1, batch.last?.relative.hasSuffix("A folder/a %.txt") == true else {
        throw ViewerError("Folder transfer planning")
    }
    try fm.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: file)
    guard (try? SendItem.collect([root])) == nil else { throw ViewerError("Followed a symbolic link") }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var formatted = false
    let sync = ClipboardSync(board: board, read: { "" }, write: { _ in throw ViewerError("Unexpected upload") })
    sync.writeFormatted = { text, html in formatted = text == "café" && html == "<b>café</b>" }
    board.setString("café", forType: .string)
    board.setString("<b>café</b>", forType: .html)
    try await sync.upload(change: board.changeCount)
    guard formatted else { throw ViewerError("Missing formatted paste") }
    board.setString("protected", forType: .init("org.nspasteboard.ConcealedType"))
    guard (try? await sync.upload(change: board.changeCount)) == nil else { throw ViewerError("Protected formatting exposed") }
    print("Transfer tokens, truncated frames, unsafe names, nested folders, links and formatted clipboard privacy passed")
}

@MainActor private func checkAdaptiveViewer() throws {
    let decoder = JSONDecoder()
    let fixture = #"{"platform":"macos","sessions":[{"id":"viewer","width":2608,"height":1686,"fps":"unknown"}],"connections":1,"direct":{"enabled":true},"lan":[{}],"codecs":[false],"update":{"current":"2.5.0","state":"available","available":"2.6.0","progress":0.4},"displays":[{"id":"main","isVirtual":false,"pixelWidth":3456,"pixelHeight":2234}]}"#
    let host = try decoder.decode(Host.self, from: Data(fixture.utf8))
    guard host.displays.count == 1, host.direct == nil, host.codecs == nil, host.lan == nil,
          host.sessions?.first?.fps == nil, !host.invalidOwnership, host.update?.progress == 0.4,
          host.update?.available == "2.6.0" else { throw ViewerError("Independent metadata decoding") }
    for malformed in [#"{"sessions":[{}],"displays":[]}"#, #"{"connections":1,"displays":[]}"#,
                      #"{"sessions":[{"id":"x"},{"id":"x"}],"displays":[]}"#] {
        let value = try decoder.decode(Host.self, from: Data(malformed.utf8))
        guard value.invalidOwnership, value.sessions == nil else { throw ViewerError("Unsafe ownership assumption") }
    }
    guard (try? decoder.decode(Host.self, from: Data(#"{"screenRecording":1,"displays":[]}"#.utf8))) == nil,
          Signaling.Refusal.parse(Data(#"{"code":"reverse-control"}"#.utf8)) == .reverse,
          Signaling.Refusal.parse(Data(#"{"code":"session-locked"}"#.utf8)) == .locked else {
        throw ViewerError("Permission or refusal lost")
    }
    let online = try decoder.decode(TailPeer.self, from: Data(
        #"{"name":"Fixture","url":"test","available":true,"latencyMs":12,"canWake":true,"viewing":true}"#.utf8))
    guard online.summary.contains("Viewing from this Mac"), online.summary.contains("Discovery 12 ms"),
          online.wakeID == nil else { throw ViewerError("Incorrect peer direction or wake eligibility") }
    #if !PUBLIC_RELEASE
    guard SessionReport.clientBuild.hasPrefix("Development build ") else { throw ViewerError("Missing build label") }
    #endif
    let headless = #"{"platform":"macos","sameDevice":false,"screenRecording":true,"accessibility":true,"sessions":[],"displays":[]}"#
    guard try decoder.decode(Host.self, from: Data(headless.utf8)).canOfferDesktop else {
        throw ViewerError("Headless host blocked")
    }
    for field in [#""sessionLocked":true"#, #""connections":1"#, #""virtualDisplays":false"#] {
        let denied = String(headless.dropLast()) + "," + field + "}"
        guard try !decoder.decode(Host.self, from: Data(denied.utf8)).canOfferDesktop else {
            throw ViewerError("Unverified desktop creation")
        }
    }
    let size = CGSize(width: 2608, height: 1686)
    var barrier = DisplayBarrier(count: 5, display: host.displays.first)
    let now = ContinuousClock.now
    barrier.verify(host, session: "other")
    _ = barrier.ready(count: 6, size: size, now: now)
    guard !barrier.ready(count: 7, size: size, now: now + .seconds(1)) else { throw ViewerError("Foreign raster accepted") }
    barrier.verify(host, session: "viewer")
    guard !barrier.ready(count: 5, size: size, now: now),
          !barrier.ready(count: 7, size: size, now: now + .seconds(1)),
          barrier.ready(count: 8, size: size, now: now + .seconds(2)) else { throw ViewerError("Scaled picture blocked") }
    var governor = StreamGovernor()
    let base = StreamTarget(fps: 120, maxBitrateMbps: 40)
    func run(_ count: Int, _ sample: VideoPerformance) -> StreamTarget {
        var target = base
        for _ in 0..<count {
            target = governor.next(base: base, sample: sample, visible: true, background: true, automatic: true)
        }
        return target
    }
    guard run(30, .init(fps: 8, jitterMS: 70, loss: 20)) == base,
          run(30, .init(traffic: true, fps: 8, jitterMS: 70, loss: 20)).maxBitrateMbps == 12,
          run(30, .init(fps: 60)).maxBitrateMbps == 12,
          run(1, .init(pathChanged: true, fps: 60, rttMS: 5)) == base,
          run(1, .init(pathChanged: true, fps: 60, rttMS: 125)) == base,
          run(25, .init(fps: 60, rttMS: 125, jitterMS: 2, loss: 0)) == base,
          run(15, .init(decodeMS: 11, fps: 60, jitterMS: 1, loss: 0, displayedFPS: 60)) ==
              StreamTarget(fps: 60, maxBitrateMbps: 40) else { throw ViewerError("Rate pressure regression") }
    var limited = StreamGovernor()
    for _ in 0..<25 {
        let current = limited.next(base: base, sample: .init(decodeMS: 11, fps: 60, jitterMS: 2, loss: 0, displayedFPS: 60),
                                   visible: true, background: true, automatic: true, appliedFPS: 60)
        guard current == base else { throw ViewerError("Compared decoder against an unapplied target") }
    }
    var monitor = MonitorOptions()
    monitor.profile = .economy
    let suite = "viewer.profile.tests." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    MonitorOptions.save(monitor, for: "host", display: "second", store: store)
    MonitorOptions.save(MonitorOptions(), for: "host", display: "first", store: store)
    MonitorOptions.save(nil, for: "host", display: "first", store: store)
    guard MonitorOptions.load("host", store: store) == ["second": monitor],
          MonitorOptions.load("other", store: store).isEmpty,
          monitor.captureEdge(pixels: CGSize(width: 2160, height: 3840), viewport: .zero, actual: false) == 1920 else {
        throw ViewerError("Display overrides leaked")
    }
    var offset = CGPoint(x: 9000,y: -9000)
    let rect = Geometry.actual(CGSize(width: 4000,height: 2000), in: CGRect(x: 0,y: 0,width: 1000,height: 500), scale: 2, offset: &offset)
    guard rect == CGRect(x: 0, y: -500, width: 2000, height: 1000),
          Geometry.point(.zero,rect) == Point(x: 0,y: 32768) else { throw ViewerError("Panned input mapping") }
    var wheel = WheelSample(point: Point(x: 20,y: 10), dx: 0, dy: 1, modifiers: 0, pixel: true, phase: 1, momentum: 0)
    let tick = wheel
    for _ in 0..<99 { if !wheel.merge(tick) { throw ViewerError("Wheel burst") } }
    var reversed = tick
    reversed.dy = -1
    guard wheel.dy == 100, !wheel.merge(reversed),
          !wheel.merge(.init(point: tick.point, dx: 0, dy: 1, modifiers: 1, pixel: true, phase: 1, momentum: 0)),
          !wheel.merge(.init(point: tick.point, dx: 0, dy: 1, modifiers: 0, pixel: true, phase: 1, momentum: 1)) else {
        throw ViewerError("Wheel boundary")
    }
    let unit = HEVCAccessUnit(Data([0,0,1,2,1,4,0,0,3,1,0,0,0,1,2,1,9,0,0]))
    guard unit?.picture == Data([0,0,0,7,2,1,4,0,0,3,1,0,0,0,3,2,1,9]),
          HEVCAccessUnit(Data([0,0,1,2,1,0,0,1])) == nil else { throw ViewerError("NAL scan") }
    let readout = VideoReadout()
    readout.serverVersion = "private-fixture"
    readout.rateNote = "private-fixture"
    readout.value = .init(codec: "private-fixture",mediaRoute: "private-fixture")
    readout.actualPixels = true
    guard !readout.report(lan: false, audio: Playback()).contains("private-fixture"),
          readout.displayShortcut(29, flags: [.control,.command,.option], repeated: false), !readout.actualPixels else {
        throw ViewerError("Report privacy or reset shortcut")
    }
    readout.benchmarkStart = 1
    for n in 1...34 {
        readout.record(.init(fps: 60, mediaRoute: "LAN", displayedFPS: 55), now: Double(n))
    }
    guard readout.benchmarkStart == nil, readout.benchmarkResult?.contains("60.00 / 55.00") == true else {
        throw ViewerError("Background benchmark failed")
    }
    var changes = 0
    let channel = ClipboardChannel(nil)
    channel.onUpdate = { changes += 1 }
    for packet in [Data([0x16]), Data([0x16,1,0,0,0,0,0,0,0]), Data([0x16,1,0,0,0,0,0,0,0])] {
        channel.receive(packet, binary: true)
    }
    guard changes == 1 else { throw ViewerError("Update event coalescing") }
    print("Scaled switches, metadata, ownership, low FPS, path changes, decoder budgets, display settings, pixel mapping, wheel, HEVC and report privacy passed")
}

@MainActor private func checkAuditFixes() async throws {
    let now = ContinuousClock.now
    let data = Data(#"{"displays":[{"id":"one","pixelWidth":3456,"pixelHeight":2234}],"sessions":[{"id":"a","width":1728,"height":1116}]}"#.utf8)
    let host = try JSONDecoder().decode(Host.self, from: data)
    let size = CGSize(width: 1728, height: 1116)
    var barrier = DisplayBarrier(count: 0, display: host.displays.first)
    for step in 1...12 {
        let time = now + .seconds(step)
        _ = barrier.needsVerification(count: step, size: size, now: time)
        guard !barrier.ready(count: step, size: size, now: time) else { throw ViewerError("Premature display input") }
    }
    guard barrier.needsVerification(count: 15, size: size, now: now + .seconds(15)) else {
        throw ViewerError("Stopped checking a delayed switch")
    }
    barrier.verify(host, session: "other")
    guard !barrier.ready(count: 15, size: size, now: now + .seconds(15)) else { throw ViewerError("Wrong session") }
    barrier.verify(host, session: "a")
    guard !barrier.ready(count: 16, size: size, now: now + .seconds(16)),
          barrier.ready(count: 17, size: size, now: now + .seconds(17)) else { throw ViewerError("Late verification failed") }

    var governor = StreamGovernor()
    func sample(_ value: VideoPerformance) -> StreamTarget {
        governor.next(base: .legacy, sample: value, visible: true, background: true, automatic: true)
    }
    var result = StreamTarget.legacy
    for _ in 1...15 { result = sample(.init(fps: 55, rttMS: 15, jitterMS: 40, loss: 6)) }
    guard result.fps == 30, result.maxBitrateMbps == 7 else { throw ViewerError("Congestion guard lost") }
    for i in 1...100 {
        result = sample(.init(fps: 30, rttMS: i % 7 == 0 ? 160 : 20, jitterMS: 5, loss: 0, displayedFPS: 30))
    }
    guard result == .legacy else { throw ViewerError("Intermittent high RTT blocked recovery") }
    var retry = SizeRetry()
    retry.record(.delayed, at: now)
    guard retry.uncertain, !retry.ready(at: now), retry.ready(at: now + .seconds(2)) else { throw ViewerError("Sizing backoff") }
    retry.record(.applied, at: now)
    guard !retry.uncertain, retry.ready(at: now) else { throw ViewerError("Sizing did not recover") }
    retry.record(.unsupported, at: now)
    guard !retry.ready(at: now + .seconds(3600)) else { throw ViewerError("Unsupported resize repeated") }
    let owner = Session()
    owner.readout.captureEdge = 1280
    for layout in [DisplayLayout.combined, .windows] {
        let group = DisplayGroup(owner: owner, anchor: "one", layout: layout)
        guard group.limit(for: "other") == nil else { throw ViewerError("Inherited small window cap") }
    }
    guard ViewerShortcut(29, [.control,.option,.command]).problem != nil,
          ViewerShortcut.standard.problem == nil else { throw ViewerError("Reset to Fit shortcut collision") }
    print("Late scaled switch, isolated RTT spikes, sizing retries, independent monitor limits and shortcut reservations passed")

    let suite = "viewer.repair." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let key = MonitorOptions.key("fixture")
    let option = MonitorOptions()
    MonitorOptions.save(option, for: "fixture", display: "a", store: prefs)
    var rows = try JSONSerialization.jsonObject(with: prefs.data(forKey: key)!) as! [String: [String: Any]]
    rows["a"]?["futureKey"] = 7
    rows["b"] = ["profile": "future"]
    prefs.set(try JSONSerialization.data(withJSONObject: rows), forKey: key)
    guard MonitorOptions.load("fixture", store: prefs) == ["a": option] else { throw ViewerError("Lost valid monitor") }
    MonitorOptions.save(option, for: "fixture", display: "a", store: prefs)
    let saved = try JSONSerialization.jsonObject(with: prefs.data(forKey: key)!) as! [String: [String: Any]]
    guard saved["a"]?["futureKey"] as? Int == 7, saved["b"]?["profile"] as? String == "future" else {
        throw ViewerError("Lost future monitor fields")
    }
    let broken = Data("invalid".utf8)
    prefs.set(broken, forKey: key)
    MonitorOptions.save(option, for: "fixture", display: "c", store: prefs)
    guard prefs.data(forKey: key + ".recovery") == broken else { throw ViewerError("Missing recovery copy") }

    var intervals = FrameIntervals()
    for i in 0...240 { intervals.record(Double(i) / 120) }
    intervals.record(2.35)
    guard let maximum = intervals.take()?.1, abs(maximum - 350) < 0.01 else { throw ViewerError("Lost late frame gap") }
    intervals.record(2.36)
    guard (intervals.take()?.1 ?? 0) < 11 else { throw ViewerError("Stale gap") }
    let readout = VideoReadout()
    func benchmark(_ mixed: Bool) -> String {
        readout.reset()
        readout.benchmarkStart = 0
        for t in 1...30 {
            readout.record(.init(traffic: true, fps: t <= 10 ? 0 : 60, mediaRoute: mixed && t > 15 ? "Tail" : "LAN"),
                           now: Double(t))
        }
        return readout.benchmarkResult ?? ""
    }
    let valid = benchmark(false)
    guard valid.contains("stalled 10.0 s"), valid.contains("pauses 40.00"), benchmark(true).contains("Mixed benchmark")
    else { throw ViewerError("Stalls or route change missing") }
    readout.reset()
    readout.benchmarkStart = 0
    readout.record(.init(fps: 5, mediaRoute: "Tail"), now: 30)
    guard readout.benchmarkResult?.contains("Incomplete") == true, benchmark(false).contains("Prior benchmark\nLAN") else {
        throw ViewerError("Sparse benchmark replaced previous comparison")
    }
    print("Independent monitor records, future fields, recovery copies, benchmark coverage, mixed routes and late gaps passed")

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("initial", forType: .string)
    var notices = 0
    let clipboard = ClipboardSync(board: board, read: { try await Task.sleep(for: .seconds(1)); return "late" }, write: { _ in })
    clipboard.onError = { _ in notices += 1 }
    clipboard.expectCopy(timeout: .milliseconds(40))
    clipboard.receive(Data([0x15]))
    try await Task.sleep(for: .milliseconds(110))
    guard notices == 1, board.string(forType: .string) == "initial" else { throw ViewerError("Silent clipboard timeout") }
    clipboard.expectCopy(timeout: .milliseconds(40))
    board.clearContents()
    board.setString("newer", forType: .string)
    try await Task.sleep(for: .milliseconds(90))
    guard notices == 1, board.string(forType: .string) == "newer" else { throw ViewerError("Stale clipboard timeout") }

    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("original")
    try Data("aaaa".utf8).write(to: url)
    let item = try SendItem.collect([url])[0]
    let payload = try item.snapshot(in: root)
    try Data("bbbb".utf8).write(to: url, options: .atomic)
    guard (try? item.validate()) == nil, try Data(contentsOf: payload) == Data("aaaa".utf8) else {
        throw ViewerError("Same-size replacement accepted")
    }
    let destination = root.appendingPathComponent("delivered")
    let canceled = Task {
        try await SignalingClient.deliver(to: destination, size: 4) { staged in
            try Data("test".utf8).write(to: staged)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw ViewerError("Partial file exposed")
            }
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    do {
        try await canceled.value
        throw ViewerError("Canceled copy published")
    } catch is CancellationError {}
    do {
        try await SignalingClient.deliver(to: destination, size: 4) { try Data([1]).write(to: $0) }
        throw CancellationError()
    } catch is ViewerError {}
    let fm = FileManager.default
    guard !fm.fileExists(atPath: destination.path) else { throw ViewerError("Truncated download published") }
    try fm.createSymbolicLink(at: destination, withDestinationURL: root.appendingPathComponent("missing"))
    do {
        try await SignalingClient.deliver(to: destination, size: 4) { try Data("test".utf8).write(to: $0) }
        throw CancellationError()
    } catch is ViewerError {}
    guard try fm.destinationOfSymbolicLink(atPath: destination.path).hasSuffix("missing"),
          try !fm.contentsOfDirectory(atPath: root.path).contains(where: { $0.hasPrefix(".tailrove-") }) else {
        throw ViewerError("Replaced a link or left a partial download")
    }
    print("Download staging, late cancellation, truncated copy and dangling link protection passed")
    try TransferSpace.check(folder: root, total: 32, largest: 16)
    guard TransferSpace.fits(total: 32, largest: 16, destination: 32, temporary: 16, shared: false),
          !TransferSpace.fits(total: 32, largest: 16, destination: 32, temporary: 16, shared: true),
          !TransferSpace.fits(total: 32, largest: 16, destination: 100, temporary: 15, shared: false)
    else { throw ViewerError("Incorrect temporary storage budget") }
    var session = "current", checks = 0
    let checkpoint = TransferCheckpoint(current: { session }, verify: { checks += 1 })
    try await checkpoint.check(at: now)
    try await checkpoint.check(at: now + .seconds(1))
    try await checkpoint.check(at: now + .seconds(4))
    guard checks == 2 else { throw ViewerError("Missing transfer recheck") }
    session = "replacement"
    do {
        try await checkpoint.check(at: now + .seconds(5))
        throw ViewerError("Transfer survived session replacement")
    } catch is CancellationError {}
    print("Clipboard expiry, upload snapshot, replacement rejection, session changes and split storage budgets passed")
}
