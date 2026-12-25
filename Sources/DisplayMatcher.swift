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

    // Earlier Swift compilers make the synthesized initializer private
    // because the timing state is private.
    #if compiler(<6.4)
    init(count: Int, display: Host.Display?) {
        self.count = count
        self.display = display
    }
    #endif

    mutating func ready(count: Int, size: CGSize, now: ContinuousClock.Instant) -> Bool {
        guard count > self.count,
              display?.pixelWidth.map({ $0 == Int(size.width) }) != false,
              display?.pixelHeight.map({ $0 == Int(size.height) }) != false else {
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
                if revision == token && changing {
                    changing = false
                    if failed { onTransition?(.failed) }
                    else if let accepted {
                        onTransition?(.confirmed(displays.first { $0.id == accepted }))
                    } else { onTransition?(.unchanged) }
                    accepted = nil
                }
            }
            do {
                if choice == nil && ownsExtension {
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
                    if choice != "virtual", !ownsExtension || !keepVirtual { try await undoChange() }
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
    func extend(_ mode: ScreenMode, anchor: String) async throws -> [Host.Display] {
        let host = try await status()
        guard !closing, manual == anchor, !changing, !deferred, (change == nil || ownsExtension),
              exclusive(host), host.platform == "macos",
              host.displays.filter({ $0.kind == .physical }).map(\.id) == [anchor] else {
            throw ViewerError("Check the displays and close other sessions before extending this Mac.")
        }
        let existing = host.displays.filter { $0.kind == .virtual }
        if !existing.isEmpty {
            guard existing.count == 1, let row = existing.first, row.id == "virtual",
                  row.isVirtual == true, row.canRestore != true else {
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
        guard exclusive(updated), updated.displays.count == 2,
              updated.displays.contains(where: { $0.id == anchor && $0.kind == .physical }),
              updated.displays.contains(where: { row.sameMode(as: $0) }) else {
            throw ViewerError("The remote displays changed during setup.")
        }
        ownsExtension = true
        workspaceFinished = false
        prepareArrangement?()
        await openWorkspace(resuming: true)
        return updated.displays
    }

    private func clearOwnership() {
        change = nil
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

    private func undoChange() async throws {
        guard let change else { return }
        let host = try await status()
        guard let row = host.displays.first(where: { $0.id == "virtual" && $0.isVirtual == true }),
              change.applied.sameMode(as: row) else {
            // An external change permanently invalidates our claim.
            clearOwnership()
            return
        }
        guard exclusive(host) else {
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
            guard exclusive(current) else { deferred = true; return }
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
