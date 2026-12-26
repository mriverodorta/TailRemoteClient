import TailRoveCore
import Foundation

private extension Host.Display {
    func sameMode(as other: Host.Display) -> Bool {
        guard let width, let height, let pixelWidth, let pixelHeight else { return false }
        return id == other.id && isVirtual == true && other.isVirtual == true &&
            width == other.width && height == other.height &&
            pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight
    }
}

// WebRTC frames have no display ID. Require a fresh delivery after the
// switch acknowledgement, a matching raster and time for the presentation queue.
struct DisplayBarrier {
    let count: Int
    let display: Host.Display?
    private let started = ContinuousClock.now
    private var first: ContinuousClock.Instant?
    private var warned = false

    private let limit: Int?
    private var confirmedSize: CGSize?
    private var lastProbe: ContinuousClock.Instant?
    init(count: Int, display: Host.Display?, limit: Int? = nil) {
        self.count = count
        self.display = display
        self.limit = limit
    }

    private func matches(_ size: CGSize) -> Bool {
        guard let width = display?.pixelWidth, let height = display?.pixelHeight else { return true }
        if size == confirmedSize || (width == Int(size.width) && height == Int(size.height)) { return true }
        guard let limit, max(width, height) > limit, min(width, height) > 0 else { return false }
        // An optimized secondary stream can be downsampled to the offer's
        // long edge. Allow for even-pixel rounding of the shorter edge.
        let scale = CGFloat(limit) / CGFloat(max(width, height))
        return abs(size.width - CGFloat(width) * scale) <= 2 && abs(size.height - CGFloat(height) * scale) <= 2
    }

    // After a live resize, TailRemote can retain the encoder's previous
    // scale factor instead of scaling the new long edge to the offer limit.
    // Verify the actual raster against this stream and the acknowledged mode.
    mutating func needsVerification(count: Int, size: CGSize, now: ContinuousClock.Instant) -> Bool {
        // A slow status response must not permanently strand a verified switch.
        let period: Duration = now - started < .seconds(10) ? .seconds(1) : .seconds(4)
        guard display != nil, count > self.count, !matches(size),
              now - started >= .milliseconds(300),
              lastProbe.map({ now - $0 >= period }) ?? true else { return false }
        lastProbe = now
        return true
    }

    mutating func verify(_ status: Host, session: String) {
        guard let display, let row = status.displays.first(where: { $0.id == display.id }),
              row.kind == display.kind, row.pixelWidth == display.pixelWidth, row.pixelHeight == display.pixelHeight,
              row.width == display.width, row.height == display.height,
              status.sessions?.filter({ $0.id == session }).count == 1,
              let w = display.pixelWidth, let h = display.pixelHeight, min(w, h) > 0,
              let stream = status.sessions?.first(where: { $0.id == session }),
              let x = stream.width, let y = stream.height, x > 0, y > 0, x <= w, y <= h else { return }
        let scale = CGFloat(max(x, y)) / CGFloat(max(w, h))
        guard abs(CGFloat(x) - CGFloat(w) * scale) <= 2, abs(CGFloat(y) - CGFloat(h) * scale) <= 2 else { return }
        confirmedSize = CGSize(width: x, height: y)
    }

    mutating func ready(count: Int, size: CGSize, now: ContinuousClock.Instant) -> Bool {
        guard count > self.count, matches(size) else {
            first = nil
            return false
        }
        if first == nil { first = now }
        return first.map { now - $0 >= .milliseconds(120) } ?? false
    }

    mutating func shouldWarn(_ now: ContinuousClock.Instant) -> Bool {
        guard !warned, now - started > .seconds(5) else { return false }
        warned = true
        return true
    }
}

@MainActor protocol DisplayAPI {
    func status() async throws -> Host
    func configureVirtual(_ mode: ScreenMode, create: Bool) async throws -> Host.Display
    func resetVirtual(remove: Bool) async throws
    func selectDisplay(_ id: String, session: String) async throws
}

// The host has a single shared virtual display. Only remove one we created,
// and only while its mode is unchanged and no other viewer is using the host.
@MainActor final class DisplayMatcher {
    private let api: DisplayAPI
    private let session: String
    private var original: String
    private var switched = false
    private var change: (applied: Host.Display, created: Bool)?
    private var manuallySized = false
    // Start following the monitor only after the first successful full-screen
    // match. Retain that mode until a move, manual override or removal.
    private(set) var followsWindow = false
    var matchedVirtual: ScreenMode? {
        guard followsWindow, ownsExtension, let change, change.created else { return nil }
        return ScreenMode(change.applied)
    }
    var createdVirtual: Bool { change?.created == true }
    private(set) var ownsExtension = false
    var workspace: ((WorkspaceAction) async -> Bool)?
    var prepareArrangement: (() -> Void)?
    var restoreWindows = true
    var keepVirtual = true
    private var companion = false
    var workspaceResult: ((String?) -> Void)?
    private var workspaceFinished = false
    private func openWorkspace(resuming: Bool) async {
        guard !companion, let workspace else { return }
        companion = await workspace(restoreWindows ? (resuming ? .resume : .adopt) : .start)
        workspaceResult?(companion ? nil : "Window restoration unavailable. Check Remote Access on the other Mac.")
    }
    private(set) var manual: String?
    private var requested: ScreenMode?
    private var revision = 0
    private var closing = false
    private var work: Task<Void, Never>?
    // Only report a switch after the host accepts it. The resolution alone
    // cannot identify a display, and creation can succeed before selection fails.
    enum Transition {
        case begin, confirmed(Host.Display?), unchanged, failed
    }
    var onTransition: ((Transition) -> Void)?
    var onDisplays: (([Host.Display]) -> Void)?
    private var displays = [Host.Display]()
    private var changing = false
    private var accepted: String?
    private(set) var deferred = false

    private func status() async throws -> Host {
        let host = try await api.status()
        displays = host.displays
        onDisplays?(displays)
        return host
    }

    private func begin() {
        if !changing { changing = true; onTransition?(.begin) }
    }

    private func select(_ id: String) async throws {
        begin()
        try await api.selectDisplay(id, session: session)
        accepted = id
        onSelection?(id)
    }

    var onSelection: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(api: DisplayAPI, session: String, original: String) {
        self.api = api
        self.session = session
        self.original = original
    }

    // Serialize host changes. An exit during creation must wait for the result
    // so that it can remove the new display instead of abandoning it.
    func update(_ mode: ScreenMode?) {
        guard !closing, mode != requested else { return }
        requested = mode
        if manual == nil { schedule() }
    }

    // A dock or Sidecar screen can disappear mid-session. Never send input
    // to a different display until it has been selected and produced a frame.
    func refreshTopology(_ rows: [Host.Display], active: String?) {
        guard !changing, !closing, let active,
              let fallback = rows.first(where: { $0.primary == true }) ?? rows.first else { return }
        if !rows.contains(where: { $0.id == original }) { original = fallback.id }
        guard !rows.contains(where: { $0.id == active }) else { return }
        switched = true
        manual = nil
        schedule()
    }

    func choose(_ display: String?) {
        guard !closing, manual != display else { return }
        manual = display
        schedule()
    }

    private func finishTransition(failed: Bool) {
        guard changing else { return }
        changing = false
        if failed { onTransition?(.failed) }
        else if let accepted {
            onTransition?(.confirmed(displays.first { $0.id == accepted }))
        } else { onTransition?(.unchanged) }
        accepted = nil
    }

    private func schedule() {
        let mode = requested
        let choice = manual
        revision += 1
        let token = revision
        if choice != nil || switched { begin() }
        let previous = work
        work = Task { [self] in
            await previous?.value
            guard revision == token else { return }
            var failed = false
            defer {
                if revision == token { finishTransition(failed: failed) }
            }
            do {
                if choice == nil && (ownsExtension || manuallySized) {
                    try await restore()
                    guard revision == token, !deferred else { return }
                }
                if choice == nil && switched && change == nil {
                    try await restore()
                    guard revision == token else { return }
                }
                if let choice {
                    let host = try await status()
                    guard revision == token else { return }
                    guard host.displays.contains(where: { $0.id == choice }) else {
                        throw ViewerError("This display is no longer available.")
                    }
                    // Go straight to the chosen monitor. Routing through the main
                    // display first would expose an unrelated desktop for a frame.
                    if choice != original || switched {
                        try await select(choice)
                        switched = choice != original
                    } else { onSelection?(choice) }
                    if choice != "virtual", !(ownsExtension || manuallySized) || !keepVirtual { try await undoChange() }
                } else if let mode {
                    try await match(mode, token: token)
                } else {
                    try await restore()
                }
            } catch {
                guard revision == token else { return }
                manual = nil
                requested = nil
                do {
                    try await restore()
                    onError?(error.localizedDescription)
                } catch {
                    failed = true
                    onError?("Could not restore the remote display. Reconnect to the host.")
                }
            }
        }
    }

    func waitForChanges() async { await work?.value }

    // Extend the desktop without selecting the new display on the main stream.
    // A virtual display that was already present belongs to the host.
    func extend(_ mode: ScreenMode, anchor: String, standalone: Bool = false, followWindow: Bool = false) async throws -> [Host.Display] {
        let host = try await status()
        let physical = host.displays.filter { $0.kind == .physical }.map(\.id)
        guard !closing, manual == anchor, !changing, !deferred, (change == nil || ownsExtension || manuallySized),
              exclusive(host), host.platform == "macos",
              physical.contains(anchor), standalone || physical.count == 1 else {
            throw ViewerError("Check the displays and close other sessions before extending this Mac.")
        }
        let existing = host.displays.filter { $0.kind == .virtual }
        if !existing.isEmpty {
            guard !standalone else { throw ViewerError("A virtual display already exists. Select it in Displays.") }
            // A host-restored temporary mode can be viewed even when only
            // the host may change or remove it. Never adopt its ownership.
            guard existing.count == 1, let row = existing.first, row.id == "virtual",
                  row.isVirtual == true, row.primary != true,
                  change == nil || canManage(row) else {
                throw ViewerError("The remote virtual display is busy or unavailable.")
            }
            if ownsExtension, change?.applied.sameMode(as: row) != true {
                throw ViewerError("The remote virtual display changed outside this session.")
            }
            // A late companion can now manage this workspace. Do not replay
            // old positions after the user has already arranged their windows.
            prepareArrangement?()
            if ownsExtension { await openWorkspace(resuming: false) }
            return host.displays
        }
        if ownsExtension { clearOwnership() }
        try Task.checkCancellation()
        let row = try await api.configureVirtual(mode, create: true)
        guard row.id == "virtual", row.isVirtual == true else {
            throw ViewerError("The host did not return a virtual display.")
        }
        // Record ownership before any cancellation, validation or further I/O.
        change = (row, true)
        guard mode.matches(row) else { throw ViewerError("The host could not match this resolution.") }
        let updated = try await status()
        guard exclusive(updated), updated.displays.count == physical.count + 1,
              updated.displays.filter({ $0.kind == .physical }).map(\.id).sorted() == physical.sorted(),
              updated.displays.contains(where: { row.sameMode(as: $0) }) else {
            throw ViewerError("The remote displays changed during setup.")
        }
        ownsExtension = true
        followsWindow = followWindow
        workspaceFinished = false
        prepareArrangement?()
        await openWorkspace(resuming: true)
        return updated.displays
    }

    // Pin the current screen so automatic matching cannot resize the new
    // desktop or race a change of full-screen mode while the POST is pending.
    func addVirtual(_ mode: ScreenMode, beside anchor: String) async throws {
        await waitForChanges()
        guard !closing, !changing, change == nil || ownsExtension, anchor != "virtual" else { throw ViewerError("Select a physical display first.") }
        let previous = manual
        manual = anchor
        do {
            _ = try await extend(mode, anchor: anchor, standalone: true)
        } catch {
            if createdVirtual && !ownsExtension { await retryUndo() }
            manual = previous
            throw error
        }
    }

    // The host marks a resized display as restorable. Only this session's
    // verified change permits further edits to a temporary mode.
    func canManage(_ row: Host.Display) -> Bool {
        guard row.id == "virtual", row.isVirtual == true, row.primary != true else { return false }
        if let change { return change.applied.sameMode(as: row) && change.applied.canRestore == row.canRestore }
        return row.removableVirtual
    }

    // Only follow a separate window for a desktop this connection created.
    // Never infer ownership from the display ID or its dimensions alone.
    func virtualWindowTarget(_ row: Host.Display, screen: ScreenMode, fullScreen: Bool) -> ScreenMode? {
        guard fullScreen || followsWindow, ownsExtension, createdVirtual,
              canManage(row), ScreenMode(row) != nil else { return nil }
        if screen.matches(row) {
            followsWindow = true
            return nil
        }
        return screen
    }

    // Keep the existing display and input channels. A second session is
    // allowed only when it is our known, live stream for the virtual pane.
    func resizeVirtual(_ expected: Host.Display, to mode: ScreenMode, active: String,
                       additionalSession: String? = nil, automatic: Bool = false) async throws -> Host.Display {
        await waitForChanges()
        guard !closing, !changing, !deferred, canManage(expected) else {
            throw ViewerError("This virtual display is busy or has changed.")
        }
        let previous = manual
        manual = active
        var configured = false
        defer { if !configured { manual = previous } }
        let host = try await status()
        let allowed = Set([session, additionalSession].compactMap { $0 })
        guard host.platform == "macos", let sessions = host.sessions, sessions.count == allowed.count,
              Set(sessions.map(\.id)) == allowed, additionalSession != session else {
            throw ViewerError("Close other sessions before resizing the virtual display.")
        }
        guard host.displays.contains(where: { $0.id == active }),
              host.displays.filter({ $0.kind == .virtual }).count == 1,
              let row = host.displays.first(where: { $0.kind == .virtual }),
              expected.sameMode(as: row), expected.canRestore == row.canRestore, canManage(row) else {
            throw ViewerError("The display changed. Review Displays and try again.")
        }
        if automatic && !(ownsExtension && createdVirtual) {
            throw ViewerError("The virtual display no longer belongs to this session.")
        }
        if mode.matches(row) {
            followsWindow = automatic
            return row
        }
        try Task.checkCancellation()
        let applied = try await api.configureVirtual(mode, create: false)
        guard applied.id == "virtual", applied.isVirtual == true, applied.primary != true else {
            throw ViewerError("The host did not confirm a virtual display.")
        }
        // Track even a rounded response so we can clean up safely later.
        followsWindow = automatic && mode.matches(applied)
        change = (applied, createdVirtual)
        manuallySized = true
        configured = true
        displays = displays.map { $0.id == "virtual" ? applied : $0 }
        onDisplays?(displays)
        return applied
    }

    // A pre-existing screen can only be removed through an explicit request.
    // Never adopt it for automatic cleanup, even when the DELETE fails.
    func removeVirtual(_ expected: Host.Display, active: String) async throws {
        await waitForChanges()
        guard !closing, !changing, canManage(expected) else {
            throw ViewerError("This display cannot be removed right now.")
        }
        let previous = manual
        manual = active
        var selectedPhysical = false
        defer { if !selectedPhysical { manual = previous } }

        func checkedHost() async throws -> Host {
            let host = try await status()
            guard host.platform == "macos", exclusive(host) else {
                throw ViewerError("Close other sessions before removing the virtual display.")
            }
            guard host.displays.filter({ $0.kind == .virtual }).count == 1,
                  let row = host.displays.first(where: { canManage($0) }),
                  expected.sameMode(as: row), expected.canRestore == row.canRestore else {
                throw ViewerError("The virtual display changed. Review Displays and try again.")
            }
            return host
        }

        let host = try await checkedHost()
        let physical = host.displays.filter { $0.kind == .physical }
        guard let anchor = physical.first(where: { $0.id == active }) ??
            physical.first(where: { $0.primary == true }) ?? physical.first else {
            throw ViewerError("Connect a physical display before removing the virtual display.")
        }
        if active != anchor.id {
            do {
                try await select(anchor.id)
                switched = anchor.id != original
                finishTransition(failed: false)
            } catch {
                finishTransition(failed: true)
                throw error
            }
        }
        manual = anchor.id
        selectedPhysical = true
        if createdVirtual {
            try await undoChange(requiring: anchor.id)
            guard !deferred else { throw ViewerError("The virtual display is in use. Try removal again later.") }
        } else {
            if active != anchor.id {
                let current = try await checkedHost()
                guard current.displays.contains(where: { $0.kind == .physical && $0.id == anchor.id }) else {
                    throw ViewerError("The physical display disconnected. Check the remote Mac.")
                }
            }
            try await api.resetVirtual(remove: true)
            clearOwnership()
            displays.removeAll { $0.id == "virtual" }
            onDisplays?(displays)
        }
        guard !displays.contains(where: { $0.kind == .virtual }) else {
            throw ViewerError("The virtual display changed. Check the remote Mac.")
        }
    }

    private func clearOwnership() {
        change = nil
        manuallySized = false
        followsWindow = false
        ownsExtension = false
        companion = false
        deferred = false
    }

    func endExtension() async {
        // Called after the secondary stream closes. Keep the ownership record
        // for another cleanup attempt on disconnect if the host is still busy.
        await waitForChanges()
        await retryUndo()
    }

    func finish() async {
        closing = true
        revision += 1
        await waitForChanges()
        await retryUndo()
    }

    private func retryUndo() async {
        for attempt in 0..<2 {
            do {
                try await undoChange()
                if !deferred { return }
            } catch { deferred = true }
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(350)) }
        }
    }

    private func match(_ mode: ScreenMode, token: Int) async throws {
        let host = try await status()
        guard revision == token else { return }
        guard let base = host.displays.first(where: { $0.id == original }) else {
            throw ViewerError("The original remote display is unavailable.")
        }
        if mode.matches(base), original != "virtual" || change == nil {
            try await restore()
            return
        }
        let virtual = host.displays.first { $0.id == "virtual" && $0.isVirtual == true }
        if virtual.map(mode.matches) != true {
            guard host.platform == "macos", host.sessions?.count == 1, exclusive(host), virtual != nil || !host.displays.contains(where: {
                $0.isVirtual == true || $0.id == "virtual"
            }) else {
                throw ViewerError("Cannot change a shared or unsupported display. Keeping the original view.")
            }
            if let change {
                guard let virtual, change.applied.sameMode(as: virtual) else {
                    throw ViewerError("The virtual display changed outside this session.")
                }
            } else if virtual?.canRestore == true {
                throw ViewerError("The remote virtual display already has a temporary resolution.")
            }
            begin()
            let row = try await api.configureVirtual(mode, create: virtual == nil)
            guard row.id == "virtual", row.isVirtual == true else {
                throw ViewerError("The host did not return a virtual display.")
            }
            displays.removeAll { $0.id == row.id }
            displays.append(row)
            onDisplays?(displays)
            if switched || original == "virtual" { accepted = row.id }
            // Record the actual mode even if the host rounded the requested size.
            change = (row, change?.created ?? (virtual == nil))
            guard mode.matches(row) else { throw ViewerError("The host could not match this resolution.") }
        }
        guard revision == token, !switched, original != "virtual" else { return }
        switched = true
        try await select("virtual")
    }

    private func restore() async throws {
        if switched {
            try await select(original)
            switched = false
        }
        try await undoChange()
    }

    private func exclusive(_ host: Host) -> Bool {
        host.sessions?.count == 1 && host.sessions?.first?.id == session
    }

    private func undoChange(requiring anchor: String? = nil) async throws {
        guard let change else { return }
        func safeToUndo(_ host: Host) -> Bool {
            guard exclusive(host) else { return false }
            guard let anchor else { return true }
            return host.displays.contains { $0.kind == .physical && $0.id == anchor } &&
                host.displays.contains { canManage($0) }
        }
        let host = try await status()
        guard let row = host.displays.first(where: { $0.id == "virtual" && $0.isVirtual == true }),
              change.applied.sameMode(as: row) else {
            // An external change permanently invalidates our claim.
            clearOwnership()
            return
        }
        guard safeToUndo(host) else {
            deferred = true
            if !closing { onError?("Shared display left in place. Cleanup will retry on disconnect.") }
            return
        }
        if ownsExtension && !workspaceFinished && workspace != nil {
            if !companion && restoreWindows { await openWorkspace(resuming: false) }
            if companion {
                // Only the primary stream remains. Let the remote client take its
                // snapshot before macOS relocates windows when the display vanishes.
                let saved = await workspace?(restoreWindows ? .save : .discard) == true
                if !saved && restoreWindows {
                    workspaceResult?("Couldn’t confirm the saved window positions. Check Remote Access on the other Mac.")
                }
                companion = false
                workspaceFinished = true
            }
            let current = try await status()
            guard current.displays.contains(where: { change.applied.sameMode(as: $0) }) else {
                clearOwnership()
                return
            }
            guard safeToUndo(current) else { deferred = true; return }
        }
        try await api.resetVirtual(remove: change.created)
        if change.created {
            displays.removeAll { $0.id == "virtual" }
            onDisplays?(displays)
        } else if let fresh = try? await api.status() {
            displays = fresh.displays
            onDisplays?(displays)
        }
        clearOwnership()
    }
}
