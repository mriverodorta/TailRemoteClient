import TailRoveCore
import SwiftUI
import CryptoKit

struct AudioPreference: Codable, Equatable {
    var grab = false
    var muted = true

    mutating func toggleSpeaker() { muted.toggle() }

    mutating func setGrab(_ enabled: Bool) {
        grab = enabled
        // A handoff starts audible. A release always stops local playback,
        // even when the user muted the stream before releasing it.
        muted = !enabled
    }

    static func key(_ device: FoundComputer) -> String {
        key(device.id)
    }

    static func key(_ id: String) -> String {
        let digest = SHA256.hash(data: Data(id.utf8))
        return "viewer.audio." + Data(digest).base64EncodedString()
    }
}

struct AudioRelease {
    var outputRestored: Bool?
    var streamStopped: Bool?
    var inactive = false

    var summary: String {
        let output = outputRestored.map { $0 ? "Output restored" : "Output unconfirmed" } ?? "Restoring output"
        let stream = streamStopped.map { $0 ? "Stream stopped" : "Stream unconfirmed" } ?? "Stopping stream"
        if inactive, streamStopped == false { return output + " · Audio inactive · Packet count unavailable" }
        return output + " · " + stream
    }
}

protocol PlaybackLink: Sendable {
    func send(_ packet: AudioLease, port: UInt16?)
    func confirm(_ request: AudioLease) async -> Bool
    func claim(_ session: String, probe: Bool, grab: Bool, group: Bool) async -> Bool
}

extension AudioLink: PlaybackLink {}

@MainActor final class Playback: ObservableObject {
    @Published private(set) var settings = AudioPreference()
    @Published private(set) var ready = false
    @Published private(set) var supportsGrab = false
    @Published private(set) var status = ""
    @Published private(set) var checking = false
    @Published private(set) var multiple = false
    var canToggle: Bool { !checking && (!supportsGrab || settings.grab) }
    private var membership: String?
    private var requiresConfirmation = false
    @Published private(set) var availability = ""

    // Switching layouts suspends a lease. Only an explicit release or lost
    // ownership changes the saved preference.
    func ownershipInterrupted() {
        guard settings.grab else { return }
        requiresConfirmation = true
        settings.setGrab(false)
        release(reportSuccess: false)
        store()
        notice?("Audio returned to the remote Mac. Grab again after the displays reconnect.")
    }

    func setMultiple(_ enabled: Bool, sessions: [String] = []) {
        let next = enabled ? AudioLease.membership(sessions) : nil
        guard multiple != enabled || membership != next else { return }
        probe?.cancel()
        if settings.grab {
            settings.setGrab(false)
            release()
        }
        multiple = enabled
        membership = next
        supportsGrab = false
        checking = false
        if !enabled || next != nil { discover() }
    }
    private var negotiation: Task<Void, Error>?
    private var progress: AudioRelease?
    private var releaseCheck: Task<Void, Never>?
    private var verification: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private weak var rtc: Receiver?
    private var api: Signaling?
    private var session = ""
    private var endpoint: Endpoint?
    private var key = ""
    private var link: (any PlaybackLink)?

    init(link: (any PlaybackLink)? = nil) { self.link = link }

    private var task: Task<Void, Never>?
    var notice: ((String) -> Void)?

    func start(_ device: FoundComputer, api: Signaling, session: String, receiver: Receiver, deferProbe: Bool = false) {
        stop()
        self.rtc = receiver
        self.api = api
        self.session = session
        endpoint = device.tail
        key = AudioPreference.key(device)
        requiresConfirmation = false
        settings = AudioPreference()
        if deferProbe { multiple = true }
        else { discover() }
    }

    private func discover() {
        guard rtc != nil else { return }
        let session = membership ?? session
        let group = multiple
        let saved = UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode(AudioPreference.self, from: $0)
        } ?? AudioPreference()
        guard let endpoint else {
            availability = "Grab Audio needs a Tailscale address."
            if !saved.grab { settings = saved; apply() }
            return
        }
        // Do not start a remembered server-only stream before checking
        // whether this computer now supports explicit audio handoff.
        checking = true
        probe = Task { [weak self] in
            var cached: AudioLink?
            var first = true
            while !Task.isCancelled {
                if self?.settings.grab == false {
                    if cached?.usable != true {
                        cached = try? await AudioLink.make(peer: endpoint, listening: false)
                    }
                    let reachable = cached != nil
                    let available = await cached?.claim(session, probe: true, group: group) ?? false
                    if !available { cached = nil }
                    guard !Task.isCancelled, let self else { return }
                    if settings.grab { cached = nil; continue }
                    availability = available ? "" : reachable ?
                        "Grab Audio unavailable. Check Remote Access, other sessions and the remote output." :
                        "Check the local TailRemote app and Tailscale connection."
                    if supportsGrab != available {
                        supportsGrab = available
                        if available && !settings.muted {
                            settings.setGrab(false)
                            release()
                        }
                    }
                    if first {
                        first = false
                        checking = false
                        if available && saved.grab && !saved.muted && !requiresConfirmation { setGrab(true) }
                        if !available && !saved.grab && !saved.muted && settings.muted { toggle() }
                    }
                }
                do { try await Task.sleep(for: .seconds(cached == nil && self?.settings.grab == false ? 40 : 12)) } catch { return }
            }
        }
    }

    func stop() {
        releaseCheck?.cancel()
        probe?.cancel()
        probe = nil
        // The companion requires exactly the same session digest and group
        // flag as the claim. Release before clearing the old membership.
        release(stopStream: false)
        settings = AudioPreference()
        supportsGrab = false
        multiple = false
        membership = nil
        availability = ""
        checking = false
        negotiation?.cancel()
        negotiation = nil
        rtc = nil
        api = nil
        session = ""
        endpoint = nil
        key = ""
        notice = nil
    }

    // A start already posted to the server must finish before a stop offer.
    // Cancelling the UI task must not discard the pending SDP answer.
    private func enqueue(_ enabled: Bool, rtc: Receiver, api: Signaling) -> Task<Void, Error> {
        let operation = Task { [previous = negotiation, session] in
            _ = await previous?.result
            try Task.checkCancellation()
            try await rtc.negotiateAudio(enabled) { offer in
                try await api.negotiateAudio(session: session, offer: offer)
            }
        }
        negotiation = operation
        return operation
    }

    private func stopTransmission(_ rtc: Receiver, api: Signaling) {
        let first = enqueue(false, rtc: rtc, api: api)
        status = progress?.summary ?? "Stopping audio stream"
        verification = Task { [weak self] in
            var problem = "Audio stop request failed"
            for attempt in 0..<3 {
                do {
                    // Never enqueue a stale stop behind a more recent grab.
                    if attempt > 0 { try await Task.sleep(for: .milliseconds(500 * attempt)) }
                    try Task.checkCancellation()
                    guard let self, self.rtc === rtc, task == nil else { return }
                    let stop = attempt == 0 ? first : enqueue(false, rtc: rtc, api: api)
                    try await stop.value
                    try Task.checkCancellation()
                    // Allow delayed packets to drain before deciding to renegotiate.
                    try await Task.sleep(for: .milliseconds(300))
                    let before = await rtc.audioStats()
                    try await Task.sleep(for: .seconds(1))
                    let after = await rtc.audioStats()
                    try Task.checkCancellation()
                    switch after.change(since: before) {
                    case .quiet:
                        progress?.streamStopped = true
                        status = progress?.summary ?? "Audio inactive · No new packets"
                        if progress?.outputRestored == true { notice?(status) }
                        return
                    case .unknown:
                        // An inactive transceiver can lose its stats object. Never
                        // confuse a missing stream or a counter reset with zero traffic.
                        progress?.streamStopped = false
                        progress?.inactive = true
                        status = progress?.summary ?? "Audio inactive · Packet count unavailable"
                        notice?(status)
                        return
                    case .advancing: break
                    }
                    problem = "Audio packets still arriving"
                } catch {
                    guard !Task.isCancelled else { return }
                    problem = (error as? ViewerError)?.message ?? "Audio stop request failed"
                }
            }
            guard !Task.isCancelled else { return }
            self?.progress?.streamStopped = false
            self?.status = self?.progress?.summary ?? ("Audio transmission unconfirmed · " + problem)
            self?.notice?("Couldn’t confirm audio stopped. Reconnect to stop the stream.")
        }
    }

    private func release(stopStream: Bool = true, reportSuccess: Bool = true) {
        progress = nil
        let started = task != nil
        verification?.cancel()
        verification = nil
        task?.cancel()
        task = nil
        rtc?.playAudio(false)
        if let link {
            // Same timestamp for each copy. A delayed release cannot cancel
            // a newer grab. The remote lease also expires after four seconds.
            var packet = AudioLease(sessionID: membership ?? session, grab: false)
            if multiple { packet.groupAudio = true }
            link.send(packet, port: nil)
            if stopStream {
                progress = AudioRelease()
                releaseCheck = Task { [weak self] in
                    let confirmed = await link.confirm(packet)
                    guard !Task.isCancelled, let self else { return }
                    progress?.outputRestored = confirmed
                    if let progress {
                        status = progress.summary
                        if !confirmed || (reportSuccess && progress.streamStopped != nil) { notice?(status) }
                    }
                }
            } else {
                for _ in 0..<2 { link.send(packet, port: nil) }
            }
        }
        link = nil
        ready = false
        status = ""
        if started, stopStream, let rtc, let api { stopTransmission(rtc, api: api) }
    }

    private func store() {
        guard !key.isEmpty else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: key)
    }

    func toggle() {
        guard canToggle else { return }
        settings.toggleSpeaker()
        store()
        apply()
    }

    func setGrab(_ enabled: Bool) {
        guard supportsGrab, settings.grab != enabled else { return }
        requiresConfirmation = false
        settings.setGrab(enabled)
        if !enabled {
            store()
            notice?("Releasing audio…")
        }
        apply()
    }

    private func apply() {
        guard let rtc, let api else { return }
        guard settings.grab || !settings.muted else { release(); return }
        if ready { rtc.playAudio(!settings.muted); return }
        guard task == nil else { return }
        verification?.cancel()
        verification = nil
        releaseCheck?.cancel()
        progress = nil
        let start = enqueue(true, rtc: rtc, api: api)
        status = "Connecting audio"
        task = Task { [weak self, session = membership ?? session, endpoint, multiple] in
            guard let self else { return }
            do {
                try await start.value
                try Task.checkCancellation()
                if settings.grab {
                    guard let endpoint else { throw ViewerError("Grab Audio requires Tailscale.") }
                    let channel = try await AudioLink.make(peer: endpoint, listening: false)
                    try Task.checkCancellation()
                    link = channel
                    guard await channel.claim(session, group: multiple) else { throw ViewerError("Grab Audio is unavailable.") }
                    try Task.checkCancellation()
                }
                ready = true
                rtc.playAudio(!settings.muted)
                store()
                if settings.grab { notice?("Audio on this Mac · Use system volume keys") }
                var previous = await rtc.audioStats()
                var stalls = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    let stats = await rtc.audioStats()
                    try Task.checkCancellation()
                    let playing = stats.duration > previous.duration
                    let signal = stats.energy > previous.energy
                    stalls = playing || stats.packets > previous.packets ? 0 : stalls + 1
                    let detail = settings.muted ? "Muted here" : signal ? "Receiving sound" :
                        playing ? "Receiving silence" : "Waiting for sound"
                    if status != detail { status = detail }
                    previous = stats
                    if stalls >= 5 {
                        throw ViewerError("No audio received. Check the remote audio source.")
                    }
                    if let link, !(await link.claim(session, probe: false, grab: true, group: multiple)) {
                        throw ViewerError("Lost Grab Audio control. Returning sound to the remote Mac.")
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                requiresConfirmation = true
                release(reportSuccess: false)
                settings.setGrab(false)
                store()
                notice?((error as? ViewerError)?.message ?? "Couldn’t start remote audio.")
            }
        }
    }
}
