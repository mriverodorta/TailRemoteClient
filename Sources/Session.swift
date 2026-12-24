import SwiftUI
import WebRTC

@MainActor final class VideoReadout: ObservableObject {
    @Published var value = VideoPerformance()
}

@MainActor final class Session: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting(String), pairing(LANPair, String), live, failed(String)
    }
    @Published private(set) var learnedProfile: Computer?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var displayKind = DisplayKind.physical
    @Published private(set) var dimensions = CGSize.zero
    let playback = Playback()
    let readout = VideoReadout()
    private(set) var receiver: Receiver?
    private var job: Task<Void, Never>?
    private var remote: (Signaling, String)?
    private var matcher: DisplayMatcher?
    private(set) var cleanup: Task<Void, Never>?
    private var generation = 0
    weak var surface: DesktopView?
    private(set) var target: FoundComputer?
    var isLAN: Bool { remote?.0.isLAN == true }

    private(set) var secureOnly = false

    func retry(tailscaleOnly: Bool? = nil) {
        guard let target else { return }
        connect(target, tailscaleOnly: tailscaleOnly ?? secureOnly)
    }

    func pair(_ pair: LANPair, code: String) {
        guard let target, case .pairing(let pending, _) = phase, pair == pending else { return }
        connect(target, pairing: (pair, code))
    }

    func connect(_ computer: FoundComputer, tailscaleOnly: Bool = false, pairLAN: Bool = false, pairing: (LANPair, String)? = nil) {
        disconnect()
        learnedProfile = nil
        target = computer
        secureOnly = tailscaleOnly
        phase = .connecting("Checking the computer…")
        let token = generation
        job = Task { [self] in
            do {
                await cleanup?.value
                guard generation == token else { return }
                cleanup = nil
                let secure = computer.tail.map { Signaling(endpoint: $0) }
                let profile = computer.profile.flatMap { $0.matches(computer) ? $0 : nil }
                let automatic = !tailscaleOnly && !pairLAN && pairing == nil
                let cached = automatic ? await profile?.pairedRoute() : nil
                guard generation == token else { return }
                var status: Host?
                var local = cached?.0
                if cached == nil {
                    status = try await secure?.status()
                    guard generation == token else { return }
                    if status?.sameDevice == true { throw ViewerError("This is your own Mac.") }
                    if !tailscaleOnly {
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
                        _ = try host.selectedDisplay()
                        if pairing != nil {
                            do { try pair.save(code) }
                            catch {
                                phase = .pairing(pair, "The passcode worked, but this Mac couldn’t save it securely. Check that the Mac is unlocked and has free disk space.")
                                return
                            }
                        }
                        try await open(lan, host: host, token: token)
                        return
                    } catch is Signaling.InvalidPasscode {
                        guard generation == token else { return }
                        if pairing == nil { pair.forget() }
                        if pairing != nil || secure == nil {
                            phase = .pairing(pair, "Incorrect passcode. Check Direct Network on the remote Mac.")
                            return
                        }
                    } catch {
                        guard generation == token else { return }
                        if secure == nil || phase == .live { throw error }
                    }
                    // Only retry setup. Never replay input or reconnect after a live session ends.
                    guard generation == token else { return }
                    closeTransport()
                    phase = .connecting("LAN unavailable. Connecting over Tailscale…")
                    await cleanup?.value
                }
                guard generation == token else { return }
                guard let secure else { throw ViewerError("This computer is no longer on the local network.") }
                if let status {
                    try await open(secure, host: status, token: token)
                } else {
                    try await open(secure, host: secure.status(), token: token)
                }
            } catch {
                guard generation == token else { return }
                disconnect()
                if error is DecodingError {
                    phase = .failed("Unexpected response. Check that the link points to a TailRemote host.")
                } else if let error = error as? URLError {
                    phase = .failed(error.localizedDescription + " Check the network and TailRemote on the other computer.")
                } else { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private func open(_ api: Signaling, host: Host, token: Int) async throws {
        let display = try host.selectedDisplay()
        guard generation == token else { return }
        phase = .connecting(api.isLAN ? "Connecting over the LAN…" : "Connecting over Tailscale…")
        let rtc = try Receiver(clipboard: ClipboardSync(read: api.clipboardText, write: api.setClipboardText))
        receiver = rtc
        let sdp = try await rtc.offer()
        guard generation == token else { return }
        let offer = Offer(sdp: sdp, displayID: display, clientId: UUID().uuidString)
        // Finish in-flight offers even after cancellation to close the exact session created.
        let pending = Task { try await api.exchange(offer) }
        let answer = try await pending.value
        guard generation == token else {
            await api.close(answer.sessionID)
            return
        }
        remote = (api, answer.sessionID)
        let initialKind = host.displays.first { $0.id == display }?.kind ?? .physical
        displayKind = initialKind
        if host.platform == "macos" {
            matcher = DisplayMatcher(api: api, session: answer.sessionID, original: display)
            matcher?.onSelection = { [weak self] id in
                guard let self, self.generation == token else { return }
                self.displayKind = id == display ? initialKind : .virtual
            }
            matcher?.onError = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.surface?.showNotice(message)
            }
        }
        try await rtc.accept(answer.sdp)
        guard generation == token else { return }
        phase = .connecting("Waiting for video and controls…")
        try await monitor(rtc)
    }

    private func monitor(_ rtc: Receiver) async throws {
        let start = ContinuousClock.now
        var unavailable: ContinuousClock.Instant?
        var previous: VideoSample?
        var nextSample = start
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let state = rtc.peer.connectionState
            if state == .failed || state == .closed {
                throw ViewerError("The remote session ended. Check that both computers are online.")
            }
            if state == .disconnected || (phase == .live && !rtc.ready) {
                if unavailable == nil { unavailable = now }
                if let unavailable, now - unavailable > .seconds(5) {
                    throw ViewerError("Connection lost. Check both computers and reconnect.")
                }
            } else { unavailable = nil }
            if rtc.ready {
                let size = rtc.meter.snapshot.size
                if dimensions != size {
                    dimensions = size
                    previous = nil
                    nextSample = now
                }
                if phase != .live {
                    phase = .live
                    if let target, let (api, id) = remote {
                        playback.start(target, api: api, session: id, receiver: rtc)
                        playback.notice = { [weak self] text in self?.surface?.showNotice(text) }
                    }
                }
                if now >= nextSample {
                    let sample = await rtc.videoSample()
                    try Task.checkCancellation()
                    readout.value = sample?.performance(since: previous) ?? VideoPerformance()
                    previous = sample
                    nextSample = now + .seconds(1)
                }
            } else if phase != .live && now - start > .seconds(15) {
                throw ViewerError("No video or input channel. Check screen access and UDP connectivity on the remote computer.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func matchFullScreen(_ screen: NSScreen?) {
        guard let matcher else { return }
        guard let screen else { matcher.update(nil); return }
        do {
            matcher.update(try ScreenMode(size: screen.frame.size, scale: screen.backingScaleFactor))
        } catch {
            matcher.update(nil)
            surface?.showNotice(error.localizedDescription)
        }
    }

    func disconnect() {
        generation += 1
        job?.cancel()
        job = nil
        closeTransport()
        phase = .idle
    }

    private func closeTransport() {
        playback.stop()
        surface?.detach()
        surface = nil
        receiver?.close()
        receiver = nil
        if let (api, id) = remote {
            cleanup = Task { [matcher] in
                await matcher?.finish()
                await api.close(id)
            }
        }
        matcher = nil
        remote = nil
        dimensions = .zero
        readout.value = VideoPerformance()
    }
}
