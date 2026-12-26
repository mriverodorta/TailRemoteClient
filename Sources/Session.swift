import TailRoveCore
import SwiftUI
import WebRTC

// One fresh peer can recover a stalled ICE check without re-sending a
// passcode. Both attempts share the original video and controls deadline.
struct StreamStartup {
    enum Action: Equatable { case wait, retryTransport, timeout }
    let start: ContinuousClock.Instant
    let canRetry: Bool

    func action(at now: ContinuousClock.Instant, checking: Bool, video: Bool, controls: Bool) -> Action {
        if video && controls { return .wait }
        let elapsed = now - start
        if elapsed >= .seconds(15) { return .timeout }
        if canRetry && checking && !video && !controls && elapsed >= .seconds(7) && elapsed < .seconds(11) {
            return .retryTransport
        }
        return .wait
    }
}

@MainActor final class Session: ObservableObject {
    enum Consent: String {
        case takeOver = "Take over session", reverse = "Disconnect and switch", create = "Add virtual display"
        var detail: String {
            switch self {
            case .takeOver: "Connecting will disconnect the current viewer and its displays."
            case .reverse: "The remote computer controls this Mac. End that connection and control the other computer instead?"
            case .create: "No display is available. Create a 1920 × 1080 virtual desktop? It will stay available after disconnecting."
            }
        }
    }
    private var consent: CheckedContinuation<Bool, Never>?
    private var mayAsk = false
    private var acceptedViewers = Set<String>()
    private var temporaryMonitors = [String: MonitorOptions]()
    private func ask(_ choice: Consent, token: Int) async throws {
        guard generation == token, !Task.isCancelled, mayAsk, consent == nil else {
            throw ViewerError("Connect manually to review the remote session.")
        }
        let approved = await withCheckedContinuation { continuation in
            consent = continuation
            phase = .confirm(choice)
        }
        guard approved, generation == token, !Task.isCancelled else { throw CancellationError() }
        phase = .connecting("Checking the remote computer…")
    }
    func approve() {
        guard let pending = consent else { return }
        consent = nil
        pending.resume(returning: true)
    }
    enum Phase: Equatable {
        case confirm(Consent)
        case idle, connecting(String), pairing(LANPair, String), live, failed(String)
    }
    @Published var workspaceNotice: String?
    @Published private(set) var learnedProfile: Computer?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var displayKind = DisplayKind.physical
    @Published private(set) var dimensions = CGSize.zero
    // A single authenticated connection owns all display streams and their cleanup.
    private var clientID = UUID().uuidString
    private(set) var group: DisplayGroup?
    private weak var linked: DisplayGroup?
    private var draining: Task<Void, Never>?
    let playback = Playback()
    let readout = VideoReadout()
    private(set) var receiver: Receiver?
    private var job: Task<Void, Never>?
    private var remote: (Signaling, String)?
    private var matcher: DisplayMatcher?
    private var virtualFitAfter: ContinuousClock.Instant?
    private(set) var cleanup: Task<Void, Never>?
    private var generation = 0
    private var governor = StreamGovernor()
    private var coveredSince: ContinuousClock.Instant?
    private var sizing: Task<Void,Never>?
    private var sizeCandidate: Int?
    private var sizeSince = ContinuousClock.now
    private var sizeRetry = SizeRetry()
    var sizeUncertain: Bool { sizeRetry.uncertain }
    private var requestedHDR = false
    private var legacySessionList = false
    private var activeOptions: ViewerOptions { readout.displayOptions.applying(to: options) }

    private func loadMonitor(_ display: String) {
        guard let target else { return }
        let saved = MonitorOptions.load(target.id)[display]
        readout.remembered = saved != nil
        readout.displayOptions = saved ?? temporaryMonitors[display] ?? MonitorOptions(options)
        readout.profile = readout.displayOptions.profile
        readout.mode = readout.displayOptions.mode
        governor = StreamGovernor()
        surface?.resetViewport()
    }

    private func configureMonitor(_ next: MonitorOptions, remember: Bool) {
        guard let target, let id = readout.activeDisplay, let rtc = receiver else { return }
        if remember || readout.remembered {
            MonitorOptions.save(remember ? next : nil, for: target.id, display: id)
        }
        temporaryMonitors[id] = remember ? nil : next
        readout.remembered = remember
        readout.displayOptions = next
        readout.profile = next.profile
        readout.mode = next.mode
        governor = StreamGovernor()
        rtc.renderMeter.configure(mode: next.mode, jitter: (readout.value.jitterMS ?? 0) / 1000)
        tune(rtc, sample: VideoPerformance())
    }

    private func fitStream(_ row: Host.Display?, rtc: Receiver) {
        guard sizeRetry.ready(at: .now), sizing == nil, group == nil, linked == nil,
              let surface, let window = surface.window, surface.visibleForPlayback, !surface.busy,
              !readout.inputBlocked, !readout.preparing, let w = row?.pixelWidth, let h = row?.pixelHeight else { return }
        let desired = readout.displayOptions.captureEdge(pixels: CGSize(width: w, height: h),
            viewport: surface.convertToBacking(surface.bounds).size, actual: readout.actualPixels)
        if desired != sizeCandidate { sizeCandidate = desired; sizeSince = .now; return }
        guard desired != videoLimit || sizeRetry.uncertain, ContinuousClock.now - sizeSince >= .seconds(1), !window.inLiveResize else { return }
        readout.preparing = true
        sizing = Task { [weak self, weak rtc] in
            guard let self else { return }
            let applied = await applyCaptureLimit(desired)
            guard !Task.isCancelled, let rtc, receiver === rtc else { return }
            sizing = nil
            readout.preparing = false
            if applied == .applied { rtc.requestPicture() }
        }
    }
    private var tuning: Task<Void, Never>?
    private var tuningFailures = 0
    private var retryTuningAfter: ContinuousClock.Instant?
    private var rateFallback = false
    private var wasHidden = false
    private var intentionalEnd = false
    private(set) var failureReport = ""
    weak var surface: DesktopView? {
        didSet { readout.desktop = surface }
    }
    private(set) var target: FoundComputer?
    private(set) var reservations = Set<String>()

    // Reserve aliases only after HTTPS status or authenticated LAN status.
    // These keys prevent duplicate sessions and never confer pairing trust.
    func reserve(_ host: Host, networks: [LocalSubnet] = LocalSubnet.current,
                 registry: ViewerSessions) throws {
        var aliases = Set<String>()
        if let url = host.url, let endpoint = try? Endpoint(url) {
            aliases.insert(endpoint.url.absoluteString)
        }
        if let direct = host.direct, direct.enabled && direct.listening {
            for address in direct.addresses {
                if let lan = LANAddress(address.address, port: direct.port, networks: networks) {
                    aliases.insert(lan.url.absoluteString)
                }
            }
        }
        guard !aliases.contains(where: { registry.busy($0, except: self) }) else {
            throw DuplicateSession()
        }
        reservations.formUnion(aliases)
    }

    private struct DuplicateSession: LocalizedError {
        var errorDescription: String? { "This computer is already open in another window." }
    }
    var isLAN: Bool { remote?.0.isLAN == true }
    var streamID: String? { remote?.1 }

    private(set) var secureOnly = false
    private(set) var options = ViewerOptions()
    private var barrier: DisplayBarrier?
    struct DisplayStart {
        let display: String?
        let layout: DisplayLayout
        var limit: Int?
    }
    private var displayStart: DisplayStart?
    private var videoLimit: Int? {
        didSet { readout.captureEdge = videoLimit }
    }
    private var triedHEVC = false
    private var downgrade = false
    var resumeFullScreen = false
    private var recoveryCount = 0
    private var recoveryTask: Task<Void, Never>?
    private var pending: Task<Answer, Error>?
    private var pendingAPI: Signaling?

    func retry(tailscaleOnly: Bool? = nil) {
        guard let target else { return }
        connect(target, tailscaleOnly: tailscaleOnly ?? secureOnly, encrypted: requireHTTPS)
    }

    private var requireHTTPS = false
    func retryEncrypted() {
        guard let target, target.tail != nil else { return }
        connect(target, encrypted: true)
    }

    func pair(_ pair: LANPair, input: String) {
        guard let target, case .pairing(let pending, _) = phase, pair == pending else { return }
        do {
            let code = try pair.address.pairingPasscode(from: input)
            connect(target, pairing: (pair, code))
        } catch {
            phase = .pairing(pair, error.message)
        }
    }

    func connect(_ computer: FoundComputer, tailscaleOnly: Bool = false, pairLAN: Bool = false, pairing: (LANPair, String)? = nil,
                 recovering: Bool = false, start: DisplayStart? = nil, encrypted: Bool = false) {
        let returning = recovering ? resumeFullScreen : start != nil && surface?.window is DisplayWindow
        disconnect()
        if !recovering {
            readout.events = []
            failureReport = ""
        } else { readout.event(.retry) }
        mayAsk = !recovering
        resumeFullScreen = returning
        displayStart = start
        videoLimit = nil
        if ViewerSessions.shared.busy(computer.id, except: self) {
            phase = .failed("This computer is already open in another window.")
            target = computer
            secureOnly = tailscaleOnly
            return
        }
        learnedProfile = nil
        target = computer
        intentionalEnd = false
        if !recovering { recoveryCount = 0 }
        if !recovering && start == nil { downgrade = false }
        triedHEVC = false
        let damagedDefaults = ViewerOptions.needsReview()
        guard !damagedDefaults, !ViewerOptions.needsReview(computer.id) else {
            phase = .failed(damagedDefaults ? "Review privacy settings in Settings before connecting." :
                "Review privacy settings in Computer Settings before connecting.")
            return
        }
        options = ViewerOptions.read(computer.id)
        let tailscaleOnly = tailscaleOnly || (computer.tail != nil && options.policy == .tail)
        secureOnly = tailscaleOnly
        if !recovering && (start == nil || encrypted) { requireHTTPS = encrypted }
        let skipDirect = tailscaleOnly || (computer.tail != nil && (options.policy == .encrypted || requireHTTPS))
        phase = .connecting("Checking the computer…")
        let token = generation
        job = Task { [self] in
            do {
                await cleanup?.value
                guard generation == token else { return }
                cleanup = nil
                let secure = computer.tail.map { Signaling(endpoint: $0) }
                let profile = computer.profile.flatMap { $0.matches(computer) ? $0 : nil }
                let automatic = !skipDirect && !pairLAN && pairing == nil
                let cached = automatic ? await profile?.pairedRoute() : nil
                guard generation == token else { return }
                var fallback: String?
                var status: Host?
                var local = cached?.0
                if cached == nil {
                    do { status = try await secure?.status() }
                    catch {
                        if automatic && profile?.lanAddress != nil {
                            throw ViewerError("No verified LAN pairing. Restore Tailscale access to verify this computer, then pair on your trusted LAN.")
                        }
                        throw error
                    }
                    guard generation == token else { return }
                    if status?.sameDevice == true { throw ViewerError("This is your own Mac.") }
                    if !skipDirect {
                        var address = secure == nil ? computer.direct : nil
                        if let status {
                            if let profile {
                                if let (updated, verified) = profile.verified(with: status) {
                                    learnedProfile = updated
                                    address = verified
                                }
                            } else {
                                address = LANAddress.preferred(for: status)
                            }
                        }
                        if let address {
                            if secure == nil, profile != nil, !(await Signaling.isListening(computer)) {
                                throw ViewerError("TailRemote is unavailable at the saved LAN address.")
                            }
                            local = await LANPair.resolve(address, tail: computer.tail)
                        }
                        guard generation == token else { return }
                    }
                }
                if local == nil && (pairLAN || pairing != nil) {
                    throw ViewerError("Couldn’t verify the LAN address. Check Direct Network and the saved address.")
                }
                if pairLAN, let local {
                    phase = .pairing(local, "")
                    return
                }
                let code = pairing?.1 ?? cached?.1 ?? local?.savedPasscode()
                if automatic && secure != nil {
                    if local == nil { fallback = "No verified LAN route on this network. Using Tailscale for setup." }
                    else if code == nil { fallback = "No usable LAN pairing. Pair on your trusted network to use LAN setup." }
                }
                // Only dual-route computers can skip pairing and use Tailscale instead.
                if let pair = local, !automatic || secure == nil || profile == nil || code != nil {
                    if let pairing, pairing.0 != pair {
                        phase = .pairing(pair, "The network changed. Check this address before pairing.")
                        return
                    }
                    guard let code else { phase = .pairing(pair, ""); return }
                    let lan = Signaling(lan: pair)
                    phase = .connecting("Connecting over the LAN…")
                    do {
                        try await lan.authenticate(code)
                        let host = try await lan.status(timeout: 3)
                        try Task.checkCancellation()
                        if let tail = computer.tail, let url = host.url, !url.isEmpty,
                           (try? Endpoint(url)) != tail { throw ViewerError("The LAN computer has a different identity.") }
                        if host.screenRecording == false || host.accessibility == false { throw Signaling.Refusal.permission }
                        if !host.displays.isEmpty { _ = try host.selectedDisplay() }
                        if pairing != nil {
                            do { try pair.save(code) }
                            catch {
                                phase = .pairing(pair, "The passcode worked, but this Mac couldn’t save it securely. Check that the Mac is unlocked and has free disk space.")
                                return
                            }
                        }
                        try await startTransport(lan, host: host, token: token)
                        return
                    } catch is Signaling.InvalidPasscode {
                        fallback = "The LAN passcode changed. Pair again to use LAN setup."
                        guard generation == token else { return }
                        if pairing == nil { pair.forget() }
                        if pairing != nil || secure == nil {
                            phase = .pairing(pair, "Incorrect passcode. Check Direct Network on the remote Mac.")
                            return
                        }
                    } catch {
                        guard generation == token else { return }
                        if secure == nil || phase == .live || !mayAsk || error is DuplicateSession ||
                           error is Signaling.Refusal || error is SessionReviewError || error is Signaling.UnsupportedOffer ||
                           error is DecodeStall || error is DecoderFailure { throw error }
                        if let timeout = error as? StartupTimeout {
                            fallback = "LAN pairing succeeded. " + timeout.rawValue + " Using verified Tailscale setup."
                        } else {
                            fallback = "LAN setup failed. Using verified Tailscale setup."
                        }
                    }
                    // This fallback handles setup failures. Live recovery starts a fresh session without replaying input.
                    guard generation == token else { return }
                    closeTransport()
                    phase = .connecting("LAN unavailable. Connecting over Tailscale…")
                    await cleanup?.value
                }
                guard generation == token else { return }
                guard let secure else { throw ViewerError("This computer is no longer on the local network.") }
                if fallback != nil { readout.event(.fallback) }
                readout.routeNote = fallback
                if let status, fallback == nil {
                    try await startTransport(secure, host: status, token: token)
                } else {
                    try await startTransport(secure, host: secure.status(), token: token)
                }
            } catch {
                guard generation == token else { return }
                let wasLive = phase == .live
                if wasLive { playback.ownershipInterrupted() }
                let codecFailure = error is Signaling.UnsupportedOffer || error is DecodeStall ||
                    (error as? StartupTimeout) == .video || error is DecoderFailure
                let fallBack = codecFailure && acceptedViewers.isEmpty && triedHEVC && !wasLive && !downgrade
                if triedHEVC && error is DecodeStall { downgrade = true }
                if fallBack { downgrade = true }
                let recoverable = wasLive || (recovering && (error is URLError || error is SessionLoss))
                if fallBack || (options.reconnect && recoverable && recoveryCount < 3) {
                    if wasLive { resumeFullScreen = surface?.window is DisplayWindow }
                    if !fallBack { recoveryCount += 1 }
                    let delay = fallBack ? 0 : 1 << (recoveryCount - 1)
                    closeTransport()
                    phase = .connecting(fallBack ? "Trying H.264…" : "Reconnecting… \(recoveryCount) of 3")
                    recoveryTask = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        guard let self, generation == token else { return }
                        connect(computer, tailscaleOnly: tailscaleOnly, recovering: true, start: fallBack ? displayStart : nil)
                    }
                    return
                }
                readout.event(error is StartupTimeout ? .timeout : error is Signaling.Refusal ? .denied :
                    error is DecodingError ? .metadata : codecFailure ? .media : .connection)
                failureReport = readout.report(lan: isLAN, audio: playback)
                disconnect()
                if error is DecodingError {
                    phase = .failed("Unexpected response. Check that the link points to a TailRemote host.")
                } else if let error = error as? URLError {
                    phase = .failed(error.localizedDescription + " Check the network and TailRemote on the other computer.")
                } else { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private struct SessionReviewError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    private struct DecoderFailure: LocalizedError {
        var errorDescription: String? { "The receiver could not negotiate this video format." }
    }

    private func startTransport(_ api: Signaling, host: Host, token: Int) async throws {
        do { try await open(api, host: host, token: token) }
        catch let stall as StalledTransport {
            guard generation == token, !Task.isCancelled, mayAsk else { throw StartupTimeout.transport }
            closeTransport()
            let route = api.isLAN ? "LAN" : "Tailscale"
            phase = .connecting("Retrying the \(route) connection…")
            await cleanup?.value
            guard generation == token, !Task.isCancelled else { throw CancellationError() }
            let current = try await api.status(timeout: 3)
            guard !current.invalidOwnership, current.sessions?.isEmpty == true,
                  current.url == host.url, current.sameDevice == host.sameDevice else { throw Signaling.Refusal.conflict }
            guard ContinuousClock.now - stall.start < .seconds(13) else { throw StartupTimeout.transport }
            readout.routeNote = "Retried \(route) after the first WebRTC connection stalled."
            readout.event(.retry)
            try await open(api, host: current, token: token, retryStart: stall.start)
        }
    }

    private func open(_ api: Signaling, host initialHost: Host, token: Int, retryStart: ContinuousClock.Instant? = nil) async throws {
        guard generation == token else { throw CancellationError() }
        var host = initialHost
        acceptedViewers.removeAll()
        if host.sameDevice == true { throw Signaling.Refusal.conflict }
        if host.sessionLocked == true { throw Signaling.Refusal.locked }
        if host.invalidOwnership { throw SessionReviewError(message: "Cannot verify active viewers. Refresh and try again.") }
        if let sessions = host.sessions, !sessions.isEmpty {
            guard mayAsk, retryStart == nil else {
                throw SessionReviewError(message: "The remote Mac has an active viewer. Reconnect manually to take control.")
            }
            try await ask(.takeOver, token: token)
            mayAsk = false
            let before = Set(sessions.map(\.id))
            host = try await api.status()
            guard let current = host.sessions, Set(current.map(\.id)).isSubset(of: before),
                  host.sameDevice != true, host.sessionLocked != true else { throw Signaling.Refusal.conflict }
            acceptedViewers = Set(current.map(\.id))
        }
        if host.canOfferDesktop {
            guard mayAsk else { throw Signaling.Refusal.conflict }
            try await ask(.create, token: token)
            mayAsk = false
            let fresh = try await api.status()
            guard generation == token, !Task.isCancelled, fresh.canOfferDesktop, fresh.url == host.url
            else { throw Signaling.Refusal.conflict }
            do {
                let mode = try ScreenMode(size: CGSize(width: 1920, height: 1080), scale: 1)
                _ = try await api.configureVirtual(mode, create: true)
                host = try await api.status()
                guard host.sessions?.isEmpty == true, host.displays.contains(where: { $0.kind == .virtual })
                else { throw Signaling.Refusal.conflict }
                workspaceNotice = "The remote virtual desktop stays available for your next connection."
            } catch {
                throw SessionReviewError(message: "Could not confirm the virtual desktop. Reconnect to check the display list.")
            }
        }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        let display = try host.selectedDisplay(preferred: displayStart?.display ?? options.screens.preferred)
        if displayStart == nil, host.platform == "macos", options.screens.lastExtended != true,
           let layout = options.screens.resume(for: host.displays) {
            displayStart = DisplayStart(display: display, layout: layout,
                limit: DisplayGroup.videoLimit(for: host.displays, settings: options.screens))
        }
        if let start = displayStart, start.layout != .single {
            if host.platform == "macos", DisplayGroup.anchor(in: host.displays, active: display) != nil {
                videoLimit = start.limit
            } else {
                displayStart = nil
                videoLimit = nil
            }
        }
        guard generation == token else { return }
        try reserve(host, registry: .shared)
        clientID = UUID().uuidString
        phase = .connecting(api.isLAN ? "Connecting over the LAN…" : "Connecting over Tailscale…")
        let hevc = !downgrade && options.codec != .h264 && HEVCDecoder.available && host.codecs?.contains("H265") == true
        triedHEVC = hevc
        readout.serverVersion = host.update?.current
        readout.serverUpdate = host.update
        let row = host.displays.first { $0.id == display }
        let screen = displayStart?.layout == .windows ? options.screens.seats?[display]?.screen : nil
        let (rtc, answer, started) = try await negotiate(api, display: display, row: row, screen: screen,
                                                hevc: hevc, token: token)
        guard generation == token else { return }
        let initialKind = host.displays.first { $0.id == display }?.kind ?? .physical
        displayKind = initialKind
        if host.platform == "macos" {
            matcher = DisplayMatcher(api: api, session: answer.sessionID, original: display)
            matcher?.restoreWindows = options.screens.restoreWindows != false
            matcher?.keepVirtual = options.screens.keepVirtual != false
            workspaceNotice = nil
            matcher?.workspaceResult = { [weak self] message in
                guard let self else { return }
                workspaceNotice = message
                if let message, generation == token { surface?.showNotice(message) }
            }
            let companion = target?.tail.map { CompanionCheck(peer: $0, session: answer.sessionID) }
            if let companion {
                Task { _ = await companion.features() }
                matcher?.workspace = { action in await companion.workspace(action) }
            }
            readout.activeDisplay = display
            readout.displays = host.displays
            readout.screenSettings = options.screens
            readout.saveScreens = { [weak self] value in
                guard let self, generation == token, let target,
                      ViewerOptions.saveScreens(value, for: target.id) else { return false }
                options.screens = value
                matcher?.restoreWindows = value.restoreWindows != false
                matcher?.keepVirtual = value.keepVirtual != false
                if value.keepVirtual == false, group == nil, let matcher, matcher.ownsExtension,
                   readout.activeDisplay != "virtual", !readout.preparing {
                    readout.preparing = true
                    draining = Task { [weak self] in
                        await matcher.endExtension()
                        guard let self, self.generation == token else { return }
                        readout.extensionAlive = matcher.ownsExtension
                        readout.preparing = false
                        if !matcher.ownsExtension { rememberLayout(.single, extended: false) }
                    }
                }
                group?.arrange()
                return true
            }
            readout.refreshArrangement = { [weak self] in
                guard let self, generation == token, let peer = target?.tail else { return }
                let expected = Set(readout.displays.map(\.id))
                let access = await companion?.features()
                let positions = access?.layout == true ?
                    await AudioLink.displayOrigins(peer: peer, session: answer.sessionID) : [:]
                guard generation == token, !Task.isCancelled, expected == Set(readout.displays.map(\.id)) else { return }
                readout.arrangement = positions
                readout.companionNote = access == nil ? "No companion reply. Check Tailscale and Remote Access." :
                    access?.workspace != true ? "Window control is off on the remote Mac." :
                    access?.accessibility != true ? "Allow Accessibility on the remote Mac." :
                    access?.layout != true ? "Position sharing is off. Using the manual arrangement." : nil
            }
            readout.reconnectDisplay = { [weak self] in
                guard let self, generation == token, let target else { return }
                connect(target, tailscaleOnly: secureOnly, start: DisplayStart(display: readout.activeDisplay, layout: .single))
            }
            readout.managePhysical = { [weak self] row, mode in
                guard let self, generation == token else { return }
                setPhysical(row, mode: mode)
            }
            readout.manageVirtual = { [weak self] action in
                guard let self, generation == token else { return }
                self.manageVirtual(action)
            }
            readout.canManageVirtual = { [weak self] row in self?.matcher?.canManage(row) == true }
            readout.createdVirtual = { [weak self] in self?.matcher?.createdVirtual == true }
            readout.extensionTarget = { [weak self] in
                ExtensionTarget.preferred(for: self?.surface?.window, saved: self?.options.screens.seats?["virtual"])
            }
            readout.extendDesktop = { [weak self] layout, choice in
                guard let self, generation == token else { return }
                extendDesktop(layout, choice: choice)
            }
            readout.selectLayout = { [weak self] layout in
                guard let self, generation == token else { return }
                self.showDisplays(layout)
            }
            readout.chooseDisplay = { [weak self] choice in
                guard let self, generation == token else { return }
                if readout.preparing { return }
                if let group {
                    if let choice, group.focusWindow(choice) { return }
                    stopGroup(then: choice, select: true)
                } else {
                    if choice == nil && matcher?.ownsExtension == true { rememberLayout(.single, extended: false) }
                    matcher?.choose(choice)
                    readout.manual = choice
                }
            }
            matcher?.onDisplays = { [weak self] displays in
                guard let self, generation == token else { return }
                readout.displays = displays
                if !displays.contains(where: { $0.kind == .virtual }) { readout.extensionAlive = false }
            }
            matcher?.onTransition = { [weak self, weak rtc] event in
                guard let self, let rtc, generation == token else { return }
                switch event {
                case .begin:
                    surface?.suspendInput(forDisplayChange: true)
                    readout.switching = true
                    barrier = nil
                case .unchanged:
                    readout.switching = false
                case .failed:
                    surface?.stage?.stopCapture(notify: false)
                    readout.switching = true
                    barrier = nil
                case .confirmed(let display):
                    rtc.requestPicture()
                    barrier = DisplayBarrier(count: rtc.meter.snapshot.count, display: display, limit: self.videoLimit)
                }
            }
            matcher?.onSelection = { [weak self] id in
                guard let self, self.generation == token else { return }
                if self.readout.activeDisplay != id { self.loadMonitor(id) }
                self.readout.activeDisplay = id
                self.displayKind = self.readout.displays.first { $0.id == id }?.kind ?? (id == "virtual" ? .virtual : .physical)
            }
            matcher?.onError = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.readout.manual = self.matcher?.manual
                self.surface?.showNotice(message)
            }
        }
        phase = .connecting("Waiting for video and controls…")
        try await monitor(rtc, startup: StreamStartup(start: retryStart ?? started, canRetry: mayAsk && retryStart == nil))
    }

    private func negotiate(_ api: Signaling, display: String, row: Host.Display?, screen: NSScreen?,
                           hevc: Bool, token: Int) async throws -> (Receiver, Answer, ContinuousClock.Instant) {
        let destination = screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        loadMonitor(display)
        let initial = activeOptions.target(local: destination?.maximumFramesPerSecond ?? 60,
                                     remote: row?.refreshRate, multiple: linked != nil || group != nil || displayStart.map { $0.layout != .single } == true)
        readout.streamTarget = initial
        readout.captureEdge = videoLimit
        let policy = StreamPolicy(display: row, hevc: hevc, options: activeOptions,
                                  headroom: destination?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        do {
            do {
                return try await offer(api, display: display, policy: policy, token: token)
            } catch is Signaling.UnsupportedOffer where initial != .legacy && acceptedViewers.isEmpty {
                guard generation == token, !Task.isCancelled else { throw CancellationError() }
                receiver?.close()
                pending = nil
                pendingAPI = nil
                rateFallback = true
                readout.streamTarget = .legacy
                readout.rateNote = "Host declined stream settings. Using 60 FPS and the host bitrate."
                return try await offer(api, display: display, policy: policy, token: token)
            }
        } catch {
            // A rejected Main10 offer must not force a route change or an
            // H.264 downgrade. Drain only this pane before retrying SDR.
            guard generation == token, policy.hdr, acceptedViewers.isEmpty, !Task.isCancelled,
                  error is Signaling.UnsupportedOffer || error is DecodeStall || error is DecoderFailure else { throw error }
            receiver?.close()
            receiver = nil
            pending = nil
            pendingAPI = nil
            let failed = remote
            remote = nil
            if let (api, id) = failed { await api.close(id) }
            guard generation == token else { throw CancellationError() }
            let legacy = StreamPolicy(display: nil, hevc: hevc, options: options, headroom: 1)
            return try await offer(api, display: display, policy: legacy, token: token)
        }
    }

    private func offer(_ api: Signaling, display: String, policy: StreamPolicy, token: Int) async throws -> (Receiver, Answer, ContinuousClock.Instant) {
        guard generation == token else { throw CancellationError() }
        // A display stream has its own input channel but shares the host pasteboard.
        let privacy = options.secureTransfers && api.isLAN
        let transfer = privacy ? target?.tail.map { Signaling(endpoint: $0) } : api
        let verify: @MainActor (Bool) async throws -> Signaling = { [weak self] files in
            guard let transfer, let self, generation == token, let (_, id) = remote else {
                throw ViewerError("Transfers require a verified connection. Check Tailscale.")
            }
            if privacy || files {
                let status = try await transfer.status(timeout: 3)
                guard generation == token, streamID == id, !status.invalidOwnership,
                      status.sessionLocked != true,
                      status.sessions?.contains(where: { $0.id == id }) ?? (!privacy && legacySessionList)
                else { throw ViewerError("Cannot verify the active session. Transfer canceled.") }
                if privacy {
                    guard status.sameDevice == false, let url = status.url,
                          let endpoint = try? Endpoint(url), endpoint == target?.tail
                    else { throw ViewerError("Cannot verify this session over HTTPS. Transfer canceled.") }
                }
            }
            try Task.checkCancellation()
            return transfer
        }
        let clipboard = linked?.owner?.receiver?.clipboard ??
            ClipboardSync(read: { try await verify(false).clipboardText() },
                          write: { try await verify(false).setClipboardText($0) })
        if linked == nil {
            if options.richPaste { clipboard.writeFormatted = { try await verify(false).formattedPaste($0, html: $1) } }
            if options.fileTransfers, let transfer {
                clipboard.transfers = FileTransfers(api: transfer, computer: target?.name ?? "remote computer",
                    verify: { _ = try await verify(true) }, sessionID: { [weak self] in self?.streamID })
            }
            readout.transferRoute = transfer == nil ? "Blocked · HTTPS required" :
                transfer?.isLAN == true ? "LAN · HTTP" : "Tailscale · HTTPS"
        }
        clipboard.allowUpload = options.clipboardToRemote
        clipboard.allowDownload = options.clipboardFromRemote
        let rtc = try Receiver(clipboard: clipboard, hevc: policy.hevc, hdr: policy.hdr, restrictMedia: secureOnly, linked: linked != nil)
        requestedHDR = policy.hdr
        rtc.renderMeter.configure(mode: activeOptions.mode, jitter: 0)
        receiver = rtc
        rtc.onUpdate = { [weak self, weak rtc] in
            guard let self, self.generation == token, self.receiver === rtc else { return }
            Task { await self.readout.refreshHost?() }
        }
        rtc.onEnd = { [weak self, weak rtc] reason in
            guard let self, let rtc, generation == token, receiver === rtc else { return }
            (linked?.owner ?? self).endedByHost(reason)
        }
        let sdp = try await rtc.offer()
        guard generation == token else { throw CancellationError() }
        // SDP generation can outlast the status used for display selection.
        // Never let a stale approval replace a viewer that arrived meanwhile.
        let latest = try await api.status(timeout: 4)
        guard generation == token, !Task.isCancelled else { throw CancellationError() }
        guard !latest.invalidOwnership, latest.sameDevice != true,
              latest.displays.contains(where: { $0.id == display }) else { throw Signaling.Refusal.conflict }
        legacySessionList = latest.sessions == nil
        if latest.sessionLocked == true { throw Signaling.Refusal.locked }
        if latest.screenRecording == false || latest.accessibility == false { throw Signaling.Refusal.permission }
        if let linked {
            guard let primary = linked.owner?.streamID,
                  latest.sessions?.contains(where: { $0.id == primary }) == true else { throw Signaling.Refusal.conflict }
        } else if let sessions = latest.sessions {
            let current = Set(sessions.map(\.id))
            guard current.isSubset(of: acceptedViewers) else { throw Signaling.Refusal.conflict }
            acceptedViewers = current
        } else if !acceptedViewers.isEmpty { throw Signaling.Refusal.conflict }
        var offer = policy.offer(sdp, display: display, client: clientID, limit: videoLimit)
        if let rate = readout.streamTarget {
            offer.fps = rate.fps
            if rate != .legacy { offer.maxBitrateMbps = rate.maxBitrateMbps }
            rtc.renderMeter.setRate(rate.fps)
        }
        // Finish in-flight offers even after cancellation to close the exact session created.
        let initialOffer = offer
        let pending = Task { try await api.exchange(initialOffer) }
        self.pending = pending
        pendingAPI = api
        let answer: Answer
        do { answer = try await pending.value }
        catch Signaling.Refusal.reverse where !api.isLAN && linked == nil && mayAsk {
            guard generation == token, !Task.isCancelled, self.pending == pending else { throw CancellationError() }
            self.pending = nil
            pendingAPI = nil
            try await ask(.reverse, token: token)
            let current = try await api.status()
            guard generation == token, !Task.isCancelled, current.sameDevice == false,
                  current.sessions?.isEmpty == true, current.sessionLocked != true,
                  current.displays.contains(where: { $0.id == display }) else { throw Signaling.Refusal.conflict }
            offer.switchDirection = true
            mayAsk = false
            let approved = offer
            let retry = Task { try await api.exchange(approved) }
            self.pending = retry
            pendingAPI = api
            answer = try await retry.value
        }
        guard generation == token else { throw CancellationError() }
        self.pending = nil
        pendingAPI = nil
        acceptedViewers.removeAll()
        remote = (api, answer.sessionID)
        do { try await rtc.accept(answer.sdp) }
        catch { throw DecoderFailure() }
        let started = ContinuousClock.now
        if policy.hdr {
            // Some peers accept Main10 but never produce a decodable picture.
            // Only retry after the transport is up. Leave ICE retries alone.
            let deadline = ContinuousClock.now + .seconds(5)
            var connected: ContinuousClock.Instant?
            while rtc.meter.snapshot.count == 0, .now < deadline {
                guard generation == token else { throw CancellationError() }
                if rtc.controlsReady {
                    if let connected, ContinuousClock.now - connected > .seconds(3) { throw DecodeStall() }
                    if connected == nil { connected = .now; rtc.requestPicture() }
                }
                if rtc.peer.connectionState == .failed { break }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        guard generation == token else { throw CancellationError() }
        return (rtc, answer, started)
    }

    private func extendDesktop(_ layout: DisplayLayout, choice: VirtualResolution, restoring: Bool = false) {
        let existing = readout.displays.first(where: { $0.kind == .virtual })
        let resume = restoring && options.matchDisplay && existing == nil
        guard let target = ExtensionTarget.preferred(for: surface?.window, saved: options.screens.seats?["virtual"],
            rows: readout.displays, choice: existing.flatMap(ScreenMode.init).map(VirtualResolution.fixed) ?? choice,
            restoring: resume ? options.screens : nil) else {
            surface?.showNotice("Choose a supported resolution in Displays.")
            playback.setMultiple(false)
            return
        }
        remote?.0.virtualRefresh = options.virtualRate(local: target.screen.maximumFramesPerSecond)
        showDisplays(layout, extending: target)
    }

    func rememberLayout(_ layout: DisplayLayout, extended: Bool, ids: [String]? = nil, seats: [String: DeskSeat]? = nil) {
        guard let target else { return }
        var value = options.screens
        value.remember(layout, extended: extended)
        // Viewing a server-owned screen must not erase the fallback for a
        // later connection on which that display is absent.
        if value.lastExtended == true, matcher?.ownsExtension == true {
            value.matchedVirtual = matcher?.matchedVirtual
        }
        if value.lastLayout != nil {
            value.displayIDs = ids?.sorted()
            if let seats { value.seats = seats }
        }
        guard value != options.screens, ViewerOptions.saveScreens(value, for: target.id) else { return }
        options.screens = value
        readout.screenSettings = value
    }

    func rememberResolution(_ resolution: VirtualResolution) {
        guard let target else { return }
        var value = options.screens
        value.virtualResolution = resolution == .main ? nil : resolution
        if matcher?.followsWindow != true { value.matchedVirtual = nil }
        guard value != options.screens else { return }
        guard ViewerOptions.saveScreens(value, for: target.id) else {
            surface?.showNotice("Could not save the virtual resolution for this Mac.")
            return
        }
        options.screens = value
        readout.screenSettings = value
    }

    // The linked stream has no matcher. Resolve its actual destination after
    // AppKit finishes moving the window, including during layout restoration.
    // Coalesce screen changes while a prior resize awaits its first frame.
    func virtualWindowMoved() {
        guard displayKind == .virtual, let linked, let owner = linked.owner, owner.group === linked,
              owner.matcher?.followsWindow == true else { return }
        owner.virtualFitAfter = .now + .milliseconds(250)
    }

    private func fitVirtualWindow() {
        guard !readout.preparing, !readout.inputBlocked, let child = group?.virtualSession,
              !child.readout.inputBlocked else { return }
        guard options.matchDisplay, readout.layout == .windows, let matcher,
              let active = readout.activeDisplay, let panel = child.surface?.window,
              let row = readout.displays.first(where: { $0.kind == .virtual }) else {
            virtualFitAfter = nil
            return
        }
        let full = panel is DisplayWindow
        // A drag can cross several monitors before the user releases it.
        guard full || (!panel.inLiveResize && NSEvent.pressedMouseButtons & 1 == 0),
              let screen = panel.screen else { return }
        virtualFitAfter = nil
        guard full || matcher.followsWindow else { return }
        do {
            let destination = try ScreenMode(size: screen.frame.size, scale: screen.backingScaleFactor)
            guard let mode = matcher.virtualWindowTarget(row, screen: destination, fullScreen: full) else { return }
            resizeVirtual(row, choice: .fixed(mode), matcher: matcher, active: active, automatic: true)
        } catch { child.surface?.showNotice(error.localizedDescription) }
    }

    private func resizeVirtual(_ row: Host.Display, choice: VirtualResolution, matcher: DisplayMatcher,
                               active: String, automatic: Bool = false) {
        let secondary = group?.virtualSession
        guard group == nil || secondary != nil, secondary?.readout.inputBlocked != true,
              let mode = choice.resolve(readout.displays, local: readout.extensionTarget?()?.mode) else {
            surface?.showNotice("Wait for the display to reconnect and choose a supported resolution.")
            return
        }
        if !automatic { virtualFitAfter = nil }
        let visible = active == "virtual" ? self : secondary
        let screen = visible?.surface?.window?.screen ?? readout.extensionTarget?()?.screen
        remote?.0.virtualRefresh = options.virtualRate(local: screen?.maximumFramesPerSecond ?? 60)
        let token = generation
        let stream = secondary?.streamID
        let previous = draining
        readout.preparing = true
        secondary?.readout.preparing = true
        draining = Task { [weak self, weak secondary, weak visible] in
            await previous?.value
            guard let self, generation == token else { return }
            defer {
                if generation == token {
                    readout.preparing = false
                    readout.manual = matcher.manual
                    secondary?.readout.preparing = false
                }
            }
            let changing = !mode.matches(row)
            if changing, let visible {
                visible.surface?.suspendInput(forDisplayChange: true)
                visible.readout.switching = true
            }
            do {
                let applied = try await matcher.resizeVirtual(row, to: mode, active: active, additionalSession: stream, automatic: automatic)
                guard generation == token else { return }
                if changing, let visible, let rtc = visible.receiver {
                    rtc.requestPicture()
                    visible.barrier = DisplayBarrier(count: rtc.meter.snapshot.count, display: applied,
                                                     limit: visible.videoLimit)
                }
                if !automatic && mode.matches(applied) { rememberResolution(choice) }
                group?.checkTopology(readout.displays)
                (visible?.surface ?? surface)?.showNotice(mode.matches(applied) ?
                    "Virtual display · " + mode.label : "The remote Mac applied a different resolution.")
            } catch {
                guard generation == token else { return }
                visible?.readout.switching = false
                (visible?.surface ?? surface)?.showNotice(error.localizedDescription)
            }
        }
    }

    private func setPhysical(_ row: Host.Display, mode: ScreenMode?) {
        guard phase == .live, group == nil, linked == nil, !readout.preparing, !readout.inputBlocked,
              readout.activeDisplay == row.id, let (api, id) = remote, let rtc = receiver else { return }
        let token = generation
        let previous = draining
        readout.preparing = true
        surface?.suspendInput(forDisplayChange: true)
        readout.switching = true
        draining = Task { [weak self] in
            await previous?.value
            guard let self, generation == token else { return }
            defer { if generation == token { readout.preparing = false } }
            do {
                let applied = try await api.setPhysical(row, to: mode, session: id)
                guard generation == token else { return }
                readout.displays = readout.displays.map { $0.id == applied.id ? applied : $0 }
                barrier = DisplayBarrier(count: rtc.meter.snapshot.count, display: applied, limit: videoLimit)
                rtc.requestPicture()
                surface?.showNotice(mode == nil ? "Original display mode restored." : "Display mode changed.")
            } catch {
                guard generation == token else { return }
                readout.switching = false
                surface?.showNotice(error.localizedDescription)
            }
        }
    }

    private func manageVirtual(_ action: VirtualDisplayAction) {
        guard phase == .live, !readout.inputBlocked, !readout.preparing,
              let matcher, let active = readout.activeDisplay else { return }
        let token = generation
        if case .resize(let row, let choice) = action {
            resizeVirtual(row, choice: choice, matcher: matcher, active: active)
            return
        }
        if let group {
            guard case .remove = action, group.extensionTarget != nil else { return }
            // Drain the secondary stream before checking exclusive access.
            // Explicit removal validates the confirmed row, even for a screen
            // that existed before the current connection.
            stopGroup(removingVirtual: true)
        }
        let previous = draining
        readout.preparing = true
        draining = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == token else { return }
            defer {
                if self.generation == token {
                    readout.preparing = false
                    readout.extensionAlive = matcher.ownsExtension
                    readout.manual = matcher.manual
                }
            }
            do {
                let notice: String
                switch action {
                case .resize: return
                case .add(let choice):
                    guard let mode = choice.resolve(readout.displays, local: readout.extensionTarget?()?.mode) else { throw ViewerError("This monitor’s size is unsupported.") }
                    remote?.0.virtualRefresh = options.virtualRate(local: readout.extensionTarget?()?.screen.maximumFramesPerSecond ?? 60)
                    try await matcher.addVirtual(mode, beside: active)
                    guard generation == token else { return }
                    rememberResolution(choice)
                    notice = "Virtual display added. Select its number to view it."
                case .remove(let row):
                    try await matcher.removeVirtual(row, active: active)
                    notice = "Virtual display removed."
                }
                guard self.generation == token else { return }
                rememberLayout(.single, extended: false)
                readout.arrangement = [:]
                surface?.showNotice(notice)
            } catch {
                if self.generation == token { surface?.showNotice(error.localizedDescription) }
            }
        }
    }

    func showDisplays(_ layout: DisplayLayout, extending extensionTarget: ExtensionTarget? = nil) {
        guard phase == .live, let (api, id) = remote, let matcher else { return }
        if layout == .single { stopGroup(); return }
        if let group { group.present(layout); return }
        guard !readout.inputBlocked, !readout.preparing else { return }
        let anchor: String
        if extensionTarget != nil {
            let panels = readout.displays.filter { $0.kind == .physical }
            guard panels.count == 1, let panel = panels.first else { return }
            anchor = panel.id
        } else {
            guard let id = DisplayGroup.anchor(in: readout.displays, active: readout.activeDisplay) else { return }
            anchor = id
        }
        // Keep the primary native for a virtual extension. Physical pairs can
        // share a capture budget without disrupting the existing peer.
        var primaryLimit: Int?
        if extensionTarget == nil,
           let limit = DisplayGroup.videoLimit(for: readout.displays, settings: options.screens),
           let row = readout.displays.first(where: { $0.id == anchor }),
           max(row.pixelWidth ?? 0, row.pixelHeight ?? 0) > limit {
            primaryLimit = limit
        }
        let group = DisplayGroup(owner: self, anchor: anchor, layout: layout, extensionTarget: extensionTarget)
        self.group = group
        readout.preparing = true
        matcher.choose(anchor)
        readout.manual = anchor
        group.start(api: api, primary: id, matcher: matcher, primaryLimit: primaryLimit)
    }

    func applyCaptureLimit(_ limit: Int?) async -> SizeRetry.Result {
        guard let (api, id) = remote, phase == .live else { return .delayed }
        if videoLimit == limit && !sizeRetry.uncertain { return .applied }
        let token = generation, display = readout.activeDisplay
        let result: SizeRetry.Result
        do {
            result = try await api.updateCaptureLimit(limit, session: id) ? .applied : .unsupported
        } catch Signaling.Refusal.rateUnsupported {
            result = .unsupported
        } catch {
            result = .delayed
        }
        guard !Task.isCancelled, token == generation, streamID == id, display == readout.activeDisplay else { return .delayed }
        sizeRetry.record(result, at: .now)
        switch result {
        case .applied:
            videoLimit = limit
            readout.sizeNote = nil
        case .unsupported:
            readout.sizeNote = "Host did not confirm live sizing. Keeping the current stream."
        case .delayed:
            readout.sizeNote = group == nil && linked == nil ?
                "Stream resize delayed. Retrying automatically." : "Stream resize delayed. Keeping the current picture."
        }
        return result
    }

    func openLinked(_ group: DisplayGroup, display: String, owner: Session, api: Signaling) {
        linked = group
        // The original stream stays native during an extension, so opening
        // or closing the virtual screen never disconnects the main desktop.
        videoLimit = group.limit(for: display)
        displayKind = owner.readout.displays.first { $0.id == display }?.kind ?? .physical
        options = owner.options
        target = owner.target
        secureOnly = owner.secureOnly
        clientID = owner.clientID
        let token = generation
        readout.activeDisplay = display
        readout.displays = owner.readout.displays
        readout.routeNote = owner.readout.routeNote
        readout.isAdditional = true
        phase = .connecting("Opening display…")
        job = Task { [self] in
            do {
                readout.serverVersion = owner.readout.serverVersion
                readout.serverUpdate = owner.readout.serverUpdate
                readout.transferRoute = owner.readout.transferRoute
                let row = owner.readout.displays.first { $0.id == display }
                let (rtc, _, started) = try await negotiate(api, display: display, row: row, screen: group.destination(display),
                                                   hevc: owner.triedHEVC, token: token)
                guard generation == token else { return }
                try await monitor(rtc, startup: StreamStartup(start: started, canRetry: false))
            } catch {
                guard generation == token else { return }
                group.recover(self)
            }
        }
    }

    func setLinkedMode(_ mode: PlaybackMode) {
        options.mode = mode
        readout.displayOptions.mode = mode
        readout.mode = mode
        receiver?.renderMeter.configure(mode: mode, jitter: (readout.value.jitterMS ?? 0) / 1000)
    }

    func stopGroup(then choice: String? = nil, select: Bool = false, closing: Bool = false,
                   failed: Bool = false, removingVirtual: Bool = false) {
        guard let group else { return }
        let automatic = select && choice == nil
        let keep = group.extensionTarget != nil && options.screens.keepVirtual != false &&
            matcher?.ownsExtension == true && !automatic && readout.layout != .single
        if !closing && !failed && !keep && choice != "virtual" { rememberLayout(.single, extended: false) }
        if closing || keep { group.rememberDesk() }
        virtualFitAfter = nil
        self.group = nil
        readout.children = []
        readout.totalMbps = nil
        let tasks = group.close()
        readout.layout = .single
        readout.streamCount = 1
        readout.preparing = !closing
        let token = generation
        let previous = draining
        draining = Task { [weak self, matcher] in
            await previous?.value
            for task in tasks { await task.value }
            if group.extensionTarget != nil, choice != "virtual", !closing, !keep, !removingVirtual {
                await matcher?.endExtension()
            }
            guard let self, generation == token, !closing else { return }
            if videoLimit != nil || sizeRetry.uncertain, let target {
                let applied = await applyCaptureLimit(nil)
                guard generation == token else { return }
                if applied == .unsupported {
                    connect(target, tailscaleOnly: secureOnly,
                            start: DisplayStart(display: select ? choice : group.anchor, layout: .single))
                    return
                }
            }
            playback.setMultiple(false)
            readout.extensionAlive = matcher?.ownsExtension == true
            readout.preparing = removingVirtual
            surface?.stage?.resizeAudioControls()
            if select {
                matcher?.choose(choice)
                readout.manual = choice
            }
        }
    }

    private struct DecodeStall: LocalizedError {
        var errorDescription: String? { "Video packets arrived without decoded frames. Try H.264." }
    }

    private struct SessionLoss: LocalizedError {
        var errorDescription: String? { "Connection lost. Check both computers and reconnect." }
    }

    private func refreshDisplays(_ status: Host) {
        guard let matcher, !readout.switching, !readout.preparing, !status.displays.isEmpty else { return }
        let rows = group?.extensionTarget == nil ? status.displays :
            status.displays.sorted { $0.kind == .physical && $1.kind == .virtual }
        readout.displays = rows
        group?.checkTopology(rows)
        matcher.refreshTopology(status.displays, active: readout.activeDisplay)
        readout.manual = matcher.manual
    }

    private struct StalledTransport: Error { let start: ContinuousClock.Instant }
    private enum StartupTimeout: String, LocalizedError {
        case transport = "WebRTC did not connect in time."
        case channels = "Video and controls did not start in time."
        case video = "Video did not start in time."
        case controls = "Controls did not start in time."
        var errorDescription: String? { rawValue + " Check screen access and UDP connectivity on the remote computer." }
    }

    private func monitor(_ rtc: Receiver, startup: StreamStartup) async throws {
        let token = generation
        let start = ContinuousClock.now
        var unavailable: ContinuousClock.Instant?
        var previous: VideoSample?
        var nextSample = start
        var nextRouteCheck = start + .seconds(4)
        var lastFrame = start
        var frameCount = 0
        var advancingPackets = 0
        var health = StreamHealth()
        var lastTopology = start
        var nextHealth = start
        var presentation = PresentationHealth()
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if now >= nextRouteCheck, let (api, _) = remote, api.isLAN {
                if linked == nil { guard await api.validNetwork() else { throw SessionLoss() } }
                try Task.checkCancellation()
                nextRouteCheck = now + .seconds(4)
            }
            let state = rtc.peer.connectionState
            if state == .failed || state == .closed {
                throw SessionLoss()
            }
            if state == .disconnected || (phase == .live && !rtc.ready) {
                if unavailable == nil { unavailable = now }
                if let unavailable, now - unavailable > .seconds(5) {
                    throw SessionLoss()
                }
            } else { unavailable = nil }
            if rtc.controlsReady && !rtc.ready && now - start > .milliseconds(900) { rtc.requestPicture() }
            if rtc.ready {
                if wasHidden && !NSApp.isHidden && surface?.visibleForPlayback == true {
                    nextSample = now
                }
                rtc.acknowledgeVideo()
                let (size, count) = rtc.meter.snapshot
                if count != frameCount {
                    let color = rtc.meter.streamColor
                    if color != readout.color { readout.color = color }
                    frameCount = count
                    lastFrame = now
                    advancingPackets = 0
                    health = StreamHealth()
                    if readout.stalled { readout.stalled = false }
                    if now - start > .seconds(30) { recoveryCount = 0 }
                }
                if dimensions != size {
                    dimensions = size
                    readout.raster = size
                    linked?.resize(self)
                    group?.arrange()
                    previous = nil
                    nextSample = now
                }
                if var waiting = barrier {
                    if let (api, id) = remote, waiting.needsVerification(count: count, size: size, now: now) {
                        let status = try? await api.liveStatus()
                        guard generation == token, receiver === rtc else { return }
                        guard barrier?.count == waiting.count else { continue }
                        if let status { waiting.verify(status, session: id) }
                    }
                    if waiting.ready(count: count, size: size, now: now) {
                        barrier = nil
                        readout.switching = false
                    } else {
                        if waiting.shouldWarn(now) {
                            surface?.stage?.stopCapture(notify: false)
                            surface?.showNotice("Waiting for a new display frame. Select another display or reconnect.")
                        }
                        barrier = waiting
                    }
                }
                if phase != .live {
                    phase = .live
                    if let target, let (api, id) = remote {
                        if readout.activeDisplay != nil {
                            readout.configureMonitor = { [weak self] next, save in
                                guard let self, generation == token else { return }
                                configureMonitor(next, remember: save)
                            }
                        }
                        if !rateFallback {
                            readout.setProfile = { [weak self, weak rtc] profile in
                                guard let self, let rtc, generation == token, receiver === rtc else { return }
                                var value = readout.displayOptions
                                value.profile = profile
                                configureMonitor(value, remember: readout.remembered)
                            }
                        }
                        readout.changeMode = { [weak self] mode in
                            guard let self, generation == token else { return }
                            if readout.remembered {
                                var value = readout.displayOptions
                                value.mode = mode
                                configureMonitor(value, remember: true)
                                return
                            }
                            if let linked, let owner = linked.owner, !owner.readout.remembered {
                                owner.readout.changeMode?(mode)
                                return
                            }
                            ViewerOptions.savePlayback(mode, for: target.id)
                            setLinkedMode(mode)
                            group?.setMode(mode)
                        }
                        let relay = api.isLAN ? target.tail.map { Signaling(endpoint: $0) } : api
                        if let relay {
                            readout.wake = { [weak self] peer in
                                guard let self, generation == token else { return }
                                Task {
                                    do {
                                        try await relay.wake(peer)
                                        if self.generation == token { self.surface?.showNotice("Wake request sent.") }
                                    } catch {
                                        if self.generation == token { self.surface?.showNotice("Could not send a wake request.") }
                                    }
                                }
                            }
                        }
                        readout.refreshHost = { [weak self] in
                            guard let receiver = self?.receiver else { return }
                            let status = try? await api.liveStatus()
                            guard let self, generation == token, self.receiver === receiver else { return }
                            if let status {
                                refreshDisplays(status)
                                readout.serverUpdate = status.update
                            }
                            if readout.diagnosticsVisible {
                                let details = try? await api.encoderStats(id)
                                guard generation == token, self.receiver === receiver, !Task.isCancelled else { return }
                                readout.encoderStats = details
                                let source = api.isLAN ? try? await relay?.status(timeout: 3) : status
                                guard generation == token, !Task.isCancelled else { return }
                                readout.wakePeers = source?.wakeablePeers?.peers ?? []
                            }
                            readout.serverFPS = status?.sessions?.first { $0.id == id }?.fps
                        }
                        if let linked {
                            linked.ready(self)
                            if displayKind == .virtual { linked.owner?.virtualFitAfter = .now }
                        } else {
                            let restoring = displayStart.map { $0.layout != .single } ??
                                (options.screens.lastExtended == true && matcher != nil && options.screens.resume(for: readout.displays) != nil)
                            playback.start(target, api: api, session: id, receiver: rtc, deferProbe: restoring)
                            playback.notice = { [weak self] text in self?.surface?.showNotice(text) }
                            if let start = displayStart {
                                displayStart = nil
                                if start.layout != .single {
                                    showDisplays(start.layout)
                                } else if let choice = start.display, readout.activeDisplay == choice {
                                    matcher?.choose(choice)
                                    readout.manual = choice
                                }
                            } else if options.screens.lastExtended == true, matcher != nil,
                                      let layout = options.screens.resume(for: readout.displays) {
                                // SwiftUI mounts the desktop after the first live frame.
                                // Wait for its window to choose the correct local monitor.
                                for _ in 0..<50 where surface?.window == nil {
                                    try await Task.sleep(for: .milliseconds(20))
                                }
                                guard generation == token else { return }
                                if surface?.window != nil, readout.manual == nil, group == nil {
                                    extendDesktop(layout, choice: options.screens.virtualResolution ?? .main, restoring: true)
                                }
                            }
                            if restoring && group == nil { playback.setMultiple(false) }
                        }
                    }
                }
                if let virtualFitAfter, now >= virtualFitAfter { fitVirtualWindow() }
                if now >= nextSample {
                    var sample = await rtc.videoSample()
                    sample?.metal = surface?.usesMetal == true
                    if let counts = await surface?.presentationCounts() {
                        sample?.displayed = counts.displayed
                        let skips = sample?.rendererDrops ?? 0
                        sample?.rendererDrops = counts.dropped + skips
                    }
                    try Task.checkCancellation()
                    if secureOnly, sample?.mediaRoute == "LAN" {
                        recoveryCount = 3
                        throw ViewerError("Media left Tailscale. Connection closed.")
                    }
                    let visible = surface?.visibleForPlayback == true && !readout.switching
                    switch presentation.check(sample, since: previous, visible: visible) {
                    case .flush:
                        readout.event(.rendererReset)
                        rtc.requestPicture()
                        readout.rendererBlocked = true
                        surface?.suspendInput()
                        surface?.resetPresentation()
                        surface?.showNotice("Restarting video presentation · Input paused")
                    case .recovered:
                        if readout.rendererBlocked { readout.rendererBlocked = false }
                    case .reconnect: throw SessionLoss()
                    case .wait:
                        if readout.rendererBlocked, sample?.metal == true, count > 0 {
                            readout.rendererBlocked = false
                        }
                    }
                    // A static desktop can legitimately have no new frames.
                    let receiving = (sample?.packets ?? 0) > (previous?.packets ?? .max)
                    var silentLoss = false
                    if now - lastTopology >= .seconds(group == nil ? 15 : 3), !readout.diagnosticsVisible,
                       !readout.switching, matcher != nil {
                        lastTopology = now
                        Task { [weak readout] in await readout?.refreshHost?() }
                    }
                    if now - lastFrame > .seconds(3), !receiving,
                       now >= nextHealth, let (api, id) = remote {
                        let status = try? await api.liveStatus()
                        try Task.checkCancellation()
                        nextHealth = now + .seconds(3)
                        if let status { refreshDisplays(status) }
                        silentLoss = health.check(status, session: id) && rtc.meter.snapshot.count == frameCount
                    }
                    if now - lastFrame > .seconds(3), receiving || unavailable != nil || readout.stalled || silentLoss {
                        rtc.requestPicture()
                        if !readout.stalled {
                            readout.event(.stalled)
                            readout.stalled = true
                            surface?.suspendInput()
                            surface?.showNotice("Waiting for video · Keyboard capture released")
                        }
                        if receiving { advancingPackets += 1 }
                        if advancingPackets >= 5 { throw DecodeStall() }
                        if now - lastFrame > .seconds(12) { throw SessionLoss() }
                    }
                    if readout.syncedAudio != rtc.synchronizedAudio { readout.syncedAudio = rtc.synchronizedAudio }
                    rtc.renderMeter.configure(mode: activeOptions.mode, jitter: sample?.jitter ?? 0)
                    var performance = sample?.performance(since: previous) ?? VideoPerformance()
                    performance.idle = health.idle && !receiving && !readout.stalled
                    performance.resumed = readout.value.idle && !performance.idle
                    performance.stalled = readout.stalled || readout.rendererBlocked
                    if let group {
                        readout.totalMbps = group.bandwidth(primary: performance.mbps)
                        group.evaluateQuality()
                    }
                    if performance.pathChanged { readout.event(.pathChange) }
                    readout.record(performance)
                    tune(rtc, sample: performance)
                    previous = sample
                    nextSample = now + .seconds(1)
                }
            } else if phase != .live {
                let video = rtc.meter.snapshot.count > 0
                let controls = rtc.controlsReady
                let checking = state == .connecting && rtc.peer.iceConnectionState == .checking
                switch startup.action(at: now, checking: checking, video: video, controls: controls) {
                case .wait: break
                case .retryTransport: throw StalledTransport(start: startup.start)
                case .timeout:
                    if video { throw StartupTimeout.controls }
                    if controls { throw StartupTimeout.video }
                    throw state == .connected ? StartupTimeout.channels : StartupTimeout.transport
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func tune(_ rtc: Receiver, sample: VideoPerformance) {
        guard let (api, id) = remote, !readout.switching, !readout.preparing, !Task.isCancelled else { return }
        let now = ContinuousClock.now
        let covered = readout.displayOptions.reduceCovered && surface?.window != nil && surface?.visibleForPlayback == false
        if !covered { coveredSince = nil } else if coveredSince == nil { coveredSince = now }
        let hidden = NSApp.isHidden || surface?.window?.isMiniaturized == true ||
            (coveredSince.map { now - $0 >= .seconds(3) } ?? false)
        if wasHidden && !hidden { rtc.requestPicture() }
        wasHidden = hidden
        let row = readout.displays.first { $0.id == readout.activeDisplay }
        let options = activeOptions
        let hdrPossible = options.allowHDR && options.codec != .h264 && row?.hdr == true &&
            (surface?.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
        let note = hdrPossible != requestedHDR ? "HDR capabilities changed. Reconnect to renegotiate color." : nil
        if readout.colorNote != note { readout.colorNote = note }
        if !hidden && tuning == nil { fitStream(row, rtc: rtc) }
        guard sizing == nil, tuning == nil, !rateFallback,
              retryTuningAfter.map({ ContinuousClock.now >= $0 }) ?? true else { return }
        let base = options.target(local: surface?.window?.screen?.maximumFramesPerSecond ?? 60,
                                  remote: row?.refreshRate, multiple: linked != nil || group != nil)
        let wanted = governor.next(base: base, sample: sample, visible: !hidden,
                                   background: options.backgroundVideo, automatic: options.videoProfile == .automatic,
                                   presenting: surface?.visibleForPlayback == true && !readout.inputBlocked,
                                   appliedFPS: readout.streamTarget?.fps)
        guard wanted != readout.streamTarget else {
            if readout.retryRate != nil { readout.retryRate = nil; readout.rateNote = nil }
            return
        }
        tuning = Task { [weak self, weak rtc] in
            do {
                try await api.updateStream(wanted, session: id)
                guard let self, let rtc, receiver === rtc, !Task.isCancelled else { return }
                readout.streamTarget = wanted
                readout.rateNote = wanted == base ? nil : hidden ? "Background bandwidth limit" : governor.reason
                rtc.renderMeter.setRate(wanted.fps)
                if !hidden { rtc.requestPicture() }
                tuningFailures = 0
                retryTuningAfter = nil
                readout.retryRate = nil
                tuning = nil
            } catch {
                guard let self, let rtc, receiver === rtc, !Task.isCancelled else { return }
                if error as? Signaling.Refusal == .rateUnsupported {
                    readout.rateNote = "Live rate changes unavailable. Keeping the current stream."
                    rateFallback = true
                    readout.setProfile = nil
                    readout.retryRate = nil
                } else {
                    tuningFailures = min(5, tuningFailures + 1)
                    retryTuningAfter = .now + .seconds(1 << tuningFailures)
                    readout.rateNote = "Rate change delayed. Retrying automatically."
                    readout.retryRate = { [weak self, weak rtc] in
                        guard let self, let rtc, receiver === rtc else { return }
                        retryTuningAfter = nil
                        tune(rtc, sample: VideoPerformance())
                    }
                }
                tuning = nil
            }
        }
    }

    private func endedByHost(_ reason: String) {
        guard !intentionalEnd else { return }
        intentionalEnd = true
        readout.event(.conflict)
        failureReport = readout.report(lan: isLAN, audio: playback)
        disconnect()
        phase = .failed(reason + " Reconnect manually to resume.")
    }

    func matchFullScreen(_ screen: NSScreen?) {
        if let linked, displayKind == .virtual, let owner = linked.owner, owner.group === linked {
            if screen != nil { owner.virtualFitAfter = .now }
            return
        }
        guard let matcher else { return }
        guard let screen, options.matchDisplay else { matcher.update(nil); return }
        do {
            remote?.0.virtualRefresh = options.virtualRate(local: screen.maximumFramesPerSecond)
            matcher.update(try ScreenMode(size: screen.frame.size, scale: screen.backingScaleFactor))
        } catch {
            matcher.update(nil)
            surface?.showNotice(error.localizedDescription)
        }
    }

    func disconnect() {
        resumeFullScreen = false
        generation += 1
        consent?.resume(returning: false)
        consent = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        job?.cancel()
        job = nil
        closeTransport()
        reservations.removeAll()
        temporaryMonitors.removeAll()
        phase = .idle
    }

    private func closeTransport() {
        sizing?.cancel()
        sizing = nil
        sizeRetry = SizeRetry()
        coveredSince = nil
        sizeCandidate = nil
        tuning?.cancel()
        tuning = nil
        governor = StreamGovernor()
        tuningFailures = 0
        retryTuningAfter = nil
        wasHidden = false
        rateFallback = false
        if linked == nil { receiver?.clipboard?.transfers?.cancel() }
        stopGroup(closing: true)
        playback.stop()
        surface?.detach()
        surface = nil
        // Keep the primary peer alive until the host has acknowledged cleanup.
        // Closing WebRTC first can remove the only session proving ownership.
        let primary = matcher != nil && remote != nil ? receiver : nil
        if primary == nil { receiver?.close() }
        receiver = nil
        let hadOffer = pending != nil && pendingAPI != nil
        if let pending, let api = pendingAPI {
            cleanup = Task {
                if let answer = try? await pending.value { await api.close(answer.sessionID) }
            }
            self.pending = nil
            pendingAPI = nil
        }
        if let (api, id) = remote {
            cleanup = Task { [matcher, draining] in
                await draining?.value
                await matcher?.finish()
                primary?.close()
                await api.close(id)
            }
        }
        if linked == nil, (remote != nil || hadOffer), let cleanup {
            var addresses = reservations
            if let target { addresses.insert(target.id) }
            ViewerSessions.shared.hold(addresses, owner: self, until: cleanup)
        }
        draining = nil
        matcher = nil
        remote = nil
        dimensions = .zero
        barrier = nil
        readout.reset()
    }
}
