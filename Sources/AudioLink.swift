import TailRoveCore
import Foundation
import ApplicationServices
import CryptoKit
import Darwin
import CoreAudio
import CoreGraphics
import ColorSync
import Network

// The control link carries no audio or passcodes. Bind to the Tailscale IPv4
// address and interface, with a single explicitly selected peer. Never open a
// wildcard socket or use the plain LAN for speaker commands.
struct AudioLease: Codable, Equatable {
    let session: String
    let request: UUID
    let grab: Bool
    let probe: Bool
    let timestamp: TimeInterval
    // Older peers interpret a layout query as a harmless capability probe.
    var inspect: Bool?
    var features: CompanionFeatures?
    var groupAudio: Bool?
    var layout: Bool?
    var drag: Bool?
    var workspace: WorkspaceAction?
    var origins: [String: CGPoint]?

    init(sessionID: String, grab: Bool, probe: Bool = false) {
        self.probe = probe
        session = Self.tag(sessionID)
        request = UUID()
        self.grab = grab
        timestamp = Date().timeIntervalSince1970
    }

    func mayShareLayout(with peer: String, store: UserDefaults = .standard) -> Bool {
        let access = CompanionPermissions(store: store)
        return layout == true && probe && grab && groupAudio == nil && origins == nil &&
            !peer.isEmpty && access.peer == peer && access.layout
    }

    static func localOrigins(for host: Host) -> [String: CGPoint] {
        var result = [String: CGPoint]()
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return [:] }
        var unmatched = [CGDirectDisplayID]()
        for id in displays.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            let key = uuid.map { (CFUUIDCreateString(nil, $0) as String).lowercased() }
            if let row = host.displays.first(where: { $0.id == key || $0.id == "display-\(id)" }) {
                result[row.id] = CGDisplayBounds(id).origin
            } else { unmatched.append(id) }
        }
        if unmatched.count == 1, host.displays.contains(where: { $0.id == "virtual" }) {
            result["virtual"] = CGDisplayBounds(unmatched[0]).origin
        }
        return result.count == host.displays.count ? result : [:]
    }

    static func tag(_ id: String) -> String {
        Data(SHA256.hash(data: Data(("audio-v1|" + id).utf8))).base64EncodedString()
    }

    // Canonical, length-delimited membership. Older clients cannot match a
    // group digest against the hash of a single server-issued session.
    static func membership(_ ids: [String]) -> String? {
        guard ids.count > 1, Set(ids).count == ids.count, !ids.contains("") else { return nil }
        return "audio-group-v1|" + ids.sorted().map { "\($0.utf8.count):\($0)" }.joined()
    }

    func matchesAudio(_ host: Host) -> Bool {
        guard groupAudio == true else { return matches(host) }
        guard host.sameDevice == true, let ids = host.sessions?.map(\.id),
              let id = Self.membership(ids) else { return false }
        return Self.tag(id) == session
    }

    func matches(_ host: Host) -> Bool {
        guard groupAudio == nil, host.sameDevice == true, let sessions = host.sessions, sessions.count == 1 else { return false }
        return Self.tag(sessions[0].id) == session
    }
}

// Retry an acknowledgement without repeating the action or extending the lease.
struct AudioRequests {
    enum Action { case accept, acknowledge, ignore }
    private var latest: AudioLease?
    private var confirmed = false

    mutating func action(for request: AudioLease) -> Action {
        if let latest {
            if request == latest { return confirmed ? .acknowledge : .accept }
            guard request.timestamp > latest.timestamp else { return .ignore }
        }
        latest = request
        confirmed = false
        return .accept
    }

    mutating func confirm() { confirmed = true }
}

final class AudioLink: @unchecked Sendable {
    private static let port: UInt16 = 37446
    private let fd: Int32
    private let peer: in_addr
    let own: Endpoint

    private init(fd: Int32, peer: in_addr, own: Endpoint) {
        self.fd = fd
        self.peer = peer
        self.own = own
    }

    deinit { Darwin.close(fd) }

    private static func tailIP(_ endpoint: Endpoint) throws -> in_addr {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard let host = endpoint.url.host, getaddrinfo(host, nil, &hints, &list) == 0, let list else {
            throw ViewerError("Grab Audio needs Tailscale on both Macs.")
        }
        defer { freeaddrinfo(list) }
        let ip = list.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        guard UInt32(bigEndian: ip.s_addr) >> 22 == 0x191 else {
            throw ViewerError("Grab Audio requires a Tailscale address.")
        }
        return ip
    }

    private static func interface(_ address: in_addr) -> UInt32? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var cursor = first
        while let item = cursor {
            cursor = item.pointee.ifa_next
            guard let ip = item.pointee.ifa_addr, ip.pointee.sa_family == AF_INET,
                  String(cString: item.pointee.ifa_name).hasPrefix("utun") else { continue }
            let value = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if value.s_addr == address.s_addr { return if_nametoindex(item.pointee.ifa_name) }
        }
        return nil
    }

    static func make(peer endpoint: Endpoint, listening: Bool) async throws -> AudioLink {
        let own = try await CompanionEndpoint.shared.resolve()
        let ip = try tailIP(own), destination = try tailIP(endpoint)
        guard ip.s_addr != destination.s_addr, var index = interface(ip), index != 0 else {
            throw ViewerError("Cannot find the Tailscale network interface.")
        }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ViewerError("Could not create the audio control link.") }
        let link = AudioLink(fd: fd, peer: destination, own: own)
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr = ip
        local.sin_port = (listening ? port : 0).bigEndian
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              withUnsafePointer(to: &local, { p in
                  p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
              }) == 0 else { throw ViewerError("Could not bind Grab Audio to Tailscale.") }
        return link
    }

    func send(_ packet: AudioLease, port: UInt16? = nil) {
        guard let data = try? JSONEncoder().encode(packet) else { return }
        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_addr = peer
        dest.sin_port = (port ?? Self.port).bigEndian
        _ = withUnsafePointer(to: &dest) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                data.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, target, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
    }

    static func inspect(peer: Endpoint, session: String) async -> CompanionFeatures? {
        guard let link = try? await make(peer: peer, listening: false) else { return nil }
        var request = AudioLease(sessionID: session, grab: true, probe: true)
        request.inspect = true
        for retry in 0..<8 {
            if retry % 4 == 0 { link.send(request) }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
            guard let (reply, port) = link.receive(), port == Self.port, reply.request == request.request,
                  reply.session == request.session, reply.probe, reply.grab else { continue }
            // Legacy viewers echo an ordinary probe and check the actual
            // permissions separately for layout and workspace operations.
            return reply.features ?? CompanionFeatures(layout: true, workspace: true, accessibility: true, modern: false)
        }
        return nil
    }

    static func displayOrigins(peer: Endpoint, session: String) async -> [String: CGPoint] {
        guard let link = try? await make(peer: peer, listening: false) else { return [:] }
        var request = AudioLease(sessionID: session, grab: true, probe: true)
        request.layout = true
        for attempt in 0..<12 {
            if Task.isCancelled { return [:] }
            if attempt % 6 == 0 { link.send(request) }
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return [:] }
            guard let (reply, port) = link.receive(), port == Self.port,
                  reply.session == request.session, reply.request == request.request,
                  reply.layout == true, reply.probe, reply.grab else { continue }
            return reply.origins ?? [:]
        }
        return [:]
    }

    func receive() -> (AudioLease, UInt16)? {
        var source = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bytes = [UInt8](repeating: 0, count: 1401)
        let count = withUnsafeMutablePointer(to: &source) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &bytes, 1401, 0, $0, &size)
            }
        }
        guard count > 0, count <= 1400, source.sin_addr.s_addr == peer.s_addr,
              let packet = try? JSONDecoder().decode(AudioLease.self, from: Data(bytes.prefix(count))),
              abs(Date().timeIntervalSince1970 - packet.timestamp) < 5 else { return nil }
        return (packet, UInt16(bigEndian: source.sin_port))
    }

    // Read only when datagrams arrive. The source retains the socket until
    // cancellation completes, so descriptor reuse cannot reach another link.
    func packets() -> AsyncStream<(AudioLease, UInt16)> {
        AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd,
                queue: DispatchQueue(label: "viewer.audio.listener"))
            reader.setEventHandler { [self] in
                if let packet = receive() { continuation.yield(packet) }
            }
            reader.setCancelHandler { [self] in
                withExtendedLifetime(self) { continuation.finish() }
            }
            let monitor = NWPathMonitor()
            let initial = interfaceIndex()
            monitor.pathUpdateHandler = { [weak self] _ in
                if self?.interfaceIndex() != initial { continuation.finish() }
            }
            continuation.onTermination = { _ in
                monitor.cancel()
                reader.cancel()
            }
            reader.resume()
            monitor.start(queue: DispatchQueue(label: "viewer.audio.route"))
        }
    }

    var usable: Bool { interfaceIndex() != nil }
    private func interfaceIndex() -> UInt32? {
        var local = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &size)
            }
        }
        return result == 0 ? Self.interface(local.sin_addr) : nil
    }

    func enableDragging(_ sessions: [String]) async -> Bool {
        await confirm(.dragRequest(sessions))
    }

    func claim(_ session: String, probe: Bool = false, grab: Bool = true, group: Bool = false) async -> Bool {
        var request = AudioLease(sessionID: session, grab: grab, probe: probe)
        if group { request.groupAudio = true }
        return await confirm(request)
    }

    func confirm(_ request: AudioLease) async -> Bool {
        let attempts = request.workspace == .save ? 42 : 24
        for n in 0..<attempts {
            if Task.isCancelled { return false }
            if n % 8 == 0 { send(request) }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return false }
            if let (reply, port) = receive(), port == Self.port, reply.request == request.request,
               reply.session == request.session, reply.grab == request.grab, reply.probe == request.probe,
               reply.drag == request.drag, reply.layout == request.layout,
               reply.groupAudio == request.groupAudio, reply.workspace == request.workspace { return true }
        }
        return false
    }
}

// Only change the output mute bit. Do not modify volume, input or device routing.
struct OutputMute {
    private var owned: AudioDeviceID?
    private var guardProcess: AudioRecovery?
    private var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    private func read(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress) -> UInt32? {
        var key = property, value: UInt32 = 0, size: UInt32 = 4
        guard AudioObjectGetPropertyData(object, &key, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func set(_ device: AudioDeviceID, _ muted: Bool) -> Bool {
        var key = property, value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &key, 0, nil, 4, &value) == noErr
    }

    private var current: AudioDeviceID? {
        let key = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return read(AudioObjectID(kAudioObjectSystemObject), key)
    }

    var supported: Bool {
        var key = property, settable: DarwinBoolean = false
        guard let device = current, device != 0, read(device, property) != nil else { return false }
        return AudioObjectIsPropertySettable(device, &key, &settable) == noErr && settable.boolValue
    }

    mutating func silence() -> Bool {
        guard let device = current, device != 0 else { return false }
        if let owned, owned != device, !restore() { return false }
        guard let muted = read(device, property) else { return false }
        if muted != 0 { return true }
        let recovery = guardProcess ?? AudioRecovery(device: device)
        guard let recovery, set(device, true) else {
            recovery?.disarm()
            return false
        }
        guardProcess = recovery
        owned = device
        return true
    }

    @discardableResult mutating func restore() -> Bool {
        guard let owned else { return true }
        guard let muted = read(owned, property), muted == 0 || set(owned, false) else { return false }
        self.owned = nil
        guardProcess?.disarm()
        guardProcess = nil
        return true
    }

    fileprivate func recover(_ device: AudioDeviceID) -> Bool {
        guard let muted = read(device, property) else { return false }
        return muted == 0 || set(device, false)
    }
}

// Reuse this executable without launching a second GUI or opening a socket.
// A pipe scoped to a single mute operation closes automatically on a crash.
final class AudioRecovery {
    static let argument = "--restore-owned-output"
    private let process = Process()
    private let pipe = Pipe()

    init?(device: AudioDeviceID) {
        guard let url = Bundle.main.executableURL, let identity = Self.identity(device) else { return nil }
        process.executableURL = url
        process.arguments = [Self.argument, String(device), identity]
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
    }

    private static func identity(_ device: AudioDeviceID) -> String? {
        var key = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        return Data(SHA256.hash(data: Data((uid.takeRetainedValue() as String).utf8))).base64EncodedString()
    }

    func disarm() {
        if process.isRunning { try? pipe.fileHandleForWriting.write(contentsOf: Data([1])) }
        try? pipe.fileHandleForWriting.close()
    }

    static func run(_ args: [String]) {
        guard args.count == 4, let device = AudioDeviceID(args[2]), device != 0,
              FileHandle.standardInput.readData(ofLength: 1).isEmpty else { return }
        for _ in 0..<10 {
            if identity(device) == args[3], OutputMute().recover(device) { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
}

@MainActor final class SpeakerHost {
    private var task: Task<Void, Never>?
    let dragHost = DisplayDragHost()
    private var output = OutputMute()
    private var expiry: Task<Void, Never>?
    private var active: String?

    func stop() {
        dragHost.stop()
        task?.cancel()
        task = nil
        release()
    }

    @discardableResult private func release() -> Bool {
        expiry?.cancel()
        expiry = nil
        active = nil
        let restored = output.restore()
        if !restored {
            expiry = Task { [weak self] in
                for _ in 0..<15 {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, active == nil, !output.restore() else { return }
                }
            }
        }
        return restored
    }

    func start(_ peer: Endpoint) {
        stop()
        task = Task {
            while !Task.isCancelled {
                guard let link = try? await AudioLink.make(peer: peer, listening: true) else {
                    try? await Task.sleep(for: .seconds(8))
                    continue
                }
                var requests = AudioRequests()
                var workspaces = AudioRequests()
                guard !Task.isCancelled else { return }
                for await (request, port) in link.packets() {
                    guard !Task.isCancelled else { return }
                    if request.inspect == true {
                        let service = HostWindows.shared
                        guard request.probe, request.grab, request.features == nil,
                              let host = await Signaling.discoveryStatus(link.own), request.matches(host),
                              !Task.isCancelled, service.viewer.peer == peer.url.absoluteString else { continue }
                        var response = request
                        response.features = CompanionFeatures(layout: service.viewer.layout,
                            workspace: service.enabled && service.viewer.windows, accessibility: AXIsProcessTrusted())
                        link.send(response, port: port)
                        continue
                    }
                    if let action = request.workspace {
                        let service = HostWindows.shared
                        guard service.permitsWindows(peer.url.absoluteString) else { continue }
                        switch workspaces.action(for: request) {
                        case .ignore: continue
                        case .acknowledge: break
                        case .accept:
                            guard let host = await Signaling.discoveryStatus(link.own),
                                  !Task.isCancelled, request.authorizesWorkspace(host),
                                  await service.workspace(action, session: request.session, peer: peer.url.absoluteString),
                                  !Task.isCancelled else { continue }
                            workspaces.confirm()
                        }
                        link.send(request, port: port)
                        continue
                    }
                    if request.drag == true {
                        let service = HostWindows.shared
                        guard service.permitsWindows(peer.url.absoluteString),
                              let host = await Signaling.discoveryStatus(link.own),
                              !Task.isCancelled, service.permitsWindows(peer.url.absoluteString),
                              request.matchesDrag(host), dragHost.enable(session: request.session) else { continue }
                        link.send(request, port: port)
                        continue
                    }
                    if request.layout == true {
                        // Layout queries cannot start, renew or end an audio lease.
                        let peer = peer.url.absoluteString
                        guard request.mayShareLayout(with: peer),
                              let host = await Signaling.discoveryStatus(link.own), request.matches(host),
                              !Task.isCancelled, request.mayShareLayout(with: peer) else { continue }
                        var reply = request
                        reply.origins = AudioLease.localOrigins(for: host)
                        link.send(reply, port: port)
                        continue
                    }
                    let access = HostWindows.shared.viewer
                    guard access.peer == peer.url.absoluteString, access.audio,
                          request.groupAudio == nil || (request.groupAudio == true && access.group) else { continue }
                    switch requests.action(for: request) {
                    case .ignore: continue
                    case .acknowledge:
                        if !request.grab || request.probe || request.session == active {
                            link.send(request, port: port)
                        }
                        continue
                    case .accept: break
                    }
                    if !request.grab {
                        guard active == nil || request.session == active, release() else { continue }
                        requests.confirm()
                        link.send(request, port: port)
                        continue
                    }
                    guard let host = await Signaling.discoveryStatus(link.own), !Task.isCancelled else { continue }
                    guard request.matchesAudio(host) else {
                        if !request.probe && active == request.session { release() }
                        continue
                    }
                    if request.probe {
                        if output.supported { requests.confirm(); link.send(request, port: port) }
                        continue
                    }
                    guard output.silence() else { release(); continue }
                    requests.confirm()
                    active = request.session
                    expiry?.cancel()
                    expiry = Task {
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        release()
                    }
                    link.send(request, port: port)
                }
                if !Task.isCancelled {
                    release()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}
