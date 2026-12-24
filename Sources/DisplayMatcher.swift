import Foundation

private extension Host.Display {
    func sameMode(as other: Host.Display) -> Bool {
        guard let width, let height, let pixelWidth, let pixelHeight else { return false }
        return id == other.id && isVirtual == true && other.isVirtual == true &&
            width == other.width && height == other.height &&
            pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight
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
    private let original: String
    private var switched = false
    private var change: (applied: Host.Display, created: Bool)?
    private(set) var manual: String?
    private var requested: ScreenMode?
    private var revision = 0
    private var closing = false
    private var work: Task<Void, Never>?
    // Only report a switch after the host accepts it. The resolution alone
    // cannot identify a display, and creation can succeed before selection fails.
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
        let previous = work
        work = Task { [self] in
            await previous?.value
            guard revision == token else { return }
            do {
                if choice != nil || (switched && change == nil) {
                    try await restore()
                    guard revision == token else { return }
                }
                if let choice {
                    let host = try await api.status()
                    guard revision == token else { return }
                    guard host.displays.contains(where: { $0.id == choice }) else {
                        throw ViewerError("This display is no longer available.")
                    }
                    if choice != original {
                        switched = true
                        try await api.selectDisplay(choice, session: session)
                    }
                    onSelection?(choice)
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
                    onError?("Could not restore the remote display. Reconnect to the host.")
                }
            }
        }
    }

    func waitForChanges() async { await work?.value }

    func finish() async {
        closing = true
        revision += 1
        await waitForChanges()
        // The stream is closing, so no need to switch its capture source.
        for attempt in 0..<2 {
            do { try await undoChange(); return }
            catch { if attempt == 0 { try? await Task.sleep(for: .milliseconds(250)) } }
        }
    }

    private func match(_ mode: ScreenMode, token: Int) async throws {
        let host = try await api.status()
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
            let row = try await api.configureVirtual(mode, create: virtual == nil)
            guard row.id == "virtual", row.isVirtual == true else {
                throw ViewerError("The host did not return a virtual display.")
            }
            // Record the actual mode even if the host rounded the requested size.
            change = (row, change?.created ?? (virtual == nil))
            guard mode.matches(row) else { throw ViewerError("The host could not match this resolution.") }
        }
        guard revision == token, !switched, original != "virtual" else { return }
        switched = true
        try await api.selectDisplay("virtual", session: session)
        onSelection?("virtual")
    }

    private func restore() async throws {
        if switched {
            try await api.selectDisplay(original, session: session)
            switched = false
            onSelection?(original)
        }
        try await undoChange()
    }

    private func exclusive(_ host: Host) -> Bool {
        host.sessions?.allSatisfy { $0.id == session } == true
    }

    private func undoChange() async throws {
        guard let change else { return }
        let host = try await api.status()
        if exclusive(host), let row = host.displays.first(where: { $0.id == "virtual" && $0.isVirtual == true }),
           change.applied.sameMode(as: row) {
            try await api.resetVirtual(remove: change.created)
        }
        self.change = nil
    }
}
