import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    public func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class SignalingClient: Sendable {
    // Only coalesce overlapping observations on this authenticated client.
    // Ownership changes, authorization and cleanup always request fresh state.
    @MainActor private var observing: Task<Host, Error>?
    @MainActor public func liveStatus() async throws -> Host {
        if let observing { return try await observing.value }
        let task = Task { try await status(timeout: 2) }
        observing = task
        defer { observing = nil }
        return try await task.value
    }

    let base: URL
    private let networkCheck: @Sendable () async -> Bool
    let http: URLSession
    public nonisolated var isLAN: Bool { base.scheme == "http" }
    // Never reuse cached ownership, clipboard contents or download responses.
    // Only a LAN client needs a cookie jar. Give each pairing a private one.
    static func configuration(lan: Bool) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        if lan { config.connectionProxyDictionary = [:] }
        else {
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
        }
        return config
    }

    private static let https = URLSession(configuration: configuration(lan: false), delegate: NoRedirect(), delegateQueue: nil)
    nonisolated private static let discovery: URLSession = {
        let config = configuration(lan: false)
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    public enum Service: Sendable { case confirmed, needsEvidence, unavailable }

    public nonisolated static func service(_ data: Data, status: Int, direct: Bool) -> Service {
        struct Identity: Decodable {
            let service: String?
            let authRequired: Bool?
        }
        guard let reply = try? JSONDecoder().decode(Identity.self, from: data) else { return .unavailable }
        if direct && status == 401 && reply.authRequired == true && reply.service == nil { return .needsEvidence }
        return (status == 200 || (direct && status == 401 && reply.authRequired == true))
            && reply.service == "tailremote" ? .confirmed : .unavailable
    }

    public static func probe(tail: Endpoint?, direct: LANAddress? = nil) async -> Service {
        let base: URL
        if let tail {
            base = tail.url
        } else if let lan = direct, LANAddress(lan.ip, port: lan.port) == lan {
            base = lan.url
        } else { return .unavailable }
        let request = URLRequest(url: base.appendingPathComponent("api/device"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        guard let (data, response) = try? await discovery.data(for: request),
              let http = response as? HTTPURLResponse else { return .unavailable }
        return service(data, status: http.statusCode, direct: tail == nil)
    }

    // Use the same short, uncached, credential-free checks as Discover. Status
    // also tells us the current direct listener when the LAN address changed.
    public nonisolated static func discoveryStatus(_ endpoint: Endpoint) async -> Host? {
        let request = URLRequest(url: endpoint.url.appendingPathComponent("api/status"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        guard let (data, response) = try? await discovery.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Host.self, from: data)
    }

    public init(endpoint: Endpoint) {
        networkCheck = { true }
        base = endpoint.url
        http = Self.https
    }

    #if VIEWER_TESTS
    public init(loopback port: UInt16) {
        networkCheck = { true }
        base = URL(string: "http://127.0.0.1:\(port)")!
        http = URLSession(configuration: Self.configuration(lan: true), delegate: NoRedirect(), delegateQueue: nil)
    }
    #endif

    /// Recheck the selected network identity before each authenticated LAN request.
    public init(lan: LANAddress, validateNetwork: @escaping @Sendable () async -> Bool) {
        networkCheck = {
            guard LANAddress(lan.ip, port: lan.port) == lan else { return false }
            return await validateNetwork()
        }
        base = lan.url
        http = URLSession(configuration: Self.configuration(lan: true), delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { if isLAN { http.invalidateAndCancel() } }

    public enum Refusal: LocalizedError {
        case reverse, locked, conflict, denied, rateUnsupported, permission
        public var errorDescription: String? {
            switch self {
            case .reverse: "The other computer is controlling this device."
            case .locked: "The remote session is locked. Unlock the host and reconnect."
            case .conflict: "The host cannot accept this session right now."
            case .denied: "Access denied. Check Tailscale access to this computer."
            case .permission: "Check screen recording and input permissions on the remote computer."
            case .rateUnsupported: "This server does not support live rate changes."
            }
        }
        public static func parse(_ data: Data) -> Self? {
            struct Reply: Decodable { let code: String }
            switch (try? JSONDecoder().decode(Reply.self, from: data))?.code {
            case "reverse-control": return .reverse
            case "session-locked": return .locked
            case "permission-denied", "screen-recording-denied": return .permission
            default: return nil
            }
        }
    }
    public struct InvalidPasscode: Error {}
    private struct UnsupportedOption: Error {}
    public struct UnsupportedOffer: LocalizedError {
        public var errorDescription: String? { "The host rejected the requested video configuration." }
    }
    public func authenticate(_ passcode: String) async throws {
        guard isLAN else { throw ViewerError("Select a LAN computer first.") }
        let payload = try JSONEncoder().encode(["token": passcode])
        _ = try await request("api/auth", method: "POST", body: payload, timeout: 3)
    }

    public func peers(force: Bool = false) async throws -> [TailPeer] {
        try JSONDecoder().decode([TailPeer].self, from: await request("api/peers", timeout: force ? 10 : 4,
                                                                    refresh: force))
    }

    public func validNetwork() async -> Bool {
        await networkCheck()
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil,
                         timeout: TimeInterval = 12, refresh: Bool = false) async throws -> Data {
        if !(await validNetwork()) {
            throw ViewerError("The local network changed. Reconnect to the computer.")
        }
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        if refresh && path == "api/peers" { request.url?.append(queryItems: [.init(name: "refresh", value: "1")]) }
        request.httpMethod = method
        request.httpBody = body
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if path == "api/offer", let refusal = Refusal.parse(data) { throw refusal }
            if path.hasSuffix("/stream"), [400,404,405,422,501].contains(status) {
                throw Refusal.rateUnsupported
            }
            switch status {
            case 400 where path == "api/offer", 422 where path == "api/offer": throw UnsupportedOffer()
            case 400 where path == "api/displays" || path == "api/displays/virtual/mode" || path == "api/clipboard",
                 422 where path == "api/displays" || path == "api/displays/virtual/mode" || path == "api/clipboard":
                throw UnsupportedOption()
            case 401 where path == "api/auth": throw InvalidPasscode()
            case 401 where isLAN, 403 where isLAN: throw ViewerError("TailRemote denied LAN access. Check Direct Network on the host.")
            case 401, 403: throw Refusal.denied
            case 409 where path.hasPrefix("api/displays"):
                throw ViewerError("The remote display is busy. Try again in a moment.")
            case 409: throw Refusal.conflict
            default: throw ViewerError("The host returned HTTP \(status). Check the TailRemote address and host version.")
            }
        }
        return data
    }

    public func status() async throws -> Host { try await status(timeout: 12) }

    public func status(timeout: TimeInterval) async throws -> Host {
        try JSONDecoder().decode(Host.self, from: await request("api/status", timeout: timeout))
    }

    @MainActor public var virtualRefresh = 60

    public func setPhysical(_ display: Host.Display, to mode: ScreenMode?, session: String) async throws -> Host.Display {
        let current = try await status()
        guard current.sessions?.map(\.id) == [session],
              let row = current.displays.first(where: { $0.id == display.id }),
              (try? Self.checkedID(row.id)) != nil,
              row.isVirtual == false, row.kind == .physical, ScreenMode(row) == ScreenMode(display),
              mode.map({ row.physicalModes.contains($0) }) ?? (row.canRestore == true) else {
            throw ViewerError("The display changed or another viewer is connected.")
        }
        let body = try mode.map { try JSONEncoder().encode($0) } ?? JSONEncoder().encode(["restore": true])
        let data = try await request("api/displays/" + row.id + "/mode", method: "POST", body: body)
        let applied = try JSONDecoder().decode(Host.Display.self, from: data)
        guard applied.id == row.id else { throw ViewerError("The display changed.") }
        return applied
    }

    public func wake(_ peer: Host.WakePeer) async throws {
        guard !isLAN, try await status(timeout: 4).wakeablePeers?.peers.contains(where: {
            $0.id == peer.id && $0.mac == peer.mac && $0.broadcast == peer.broadcast && $0.name == peer.name
        }) == true else { throw ViewerError("The computer is no longer available to wake.") }
        let body = try JSONEncoder().encode(["mac": peer.mac, "broadcast": peer.broadcast])
        _ = try await request("api/wake", method: "POST", body: body, timeout: 5)
    }

    @MainActor public func configureVirtual(_ mode: ScreenMode, create: Bool) async throws -> Host.Display {
        let path = create ? "api/displays" : "api/displays/virtual/mode"
        let body = try JSONSerialization.data(withJSONObject: [
            "width": mode.width, "height": mode.height, "hiDPI": mode.hiDPI, "refreshRate": virtualRefresh
        ] as [String: Any])
        let data: Data
        do { data = try await request(path, method: "POST", body: body) }
        catch is UnsupportedOption {
            // Only retry a rejected payload. A timeout may already have created a display.
            try Task.checkCancellation()
            do { data = try await request(path, method: "POST", body: JSONEncoder().encode(mode)) }
            catch is UnsupportedOption { throw ViewerError("The host rejected this virtual display mode.") }
        }
        return try JSONDecoder().decode(Host.Display.self, from: data)
    }

    public func resetVirtual(remove: Bool) async throws {
        if remove {
            _ = try await request("api/displays/virtual", method: "DELETE")
        } else {
            _ = try await request("api/displays/virtual/mode", method: "POST",
                                  body: JSONEncoder().encode(["restore": true]))
        }
    }

    static func checkedID(_ id: String) throws -> String {
        guard (1...128).contains(id.utf8.count), id.utf8.allSatisfy({
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }) else { throw ViewerError("The server returned an invalid session or display identifier.") }
        return id
    }

    public func updateStream(_ target: StreamTarget, session: String) async throws {
        _ = try await request("api/sessions/" + Self.checkedID(session) + "/stream", method: "POST",
                              body: JSONEncoder().encode(target), timeout: 3)
    }

    public func encoderStats(_ session: String) async throws -> EncoderStats {
        let data = try await request("api/sessions/" + Self.checkedID(session) + "/stats", timeout: 2)
        return try JSONDecoder().decode(EncoderStats.self, from: data)
    }

    public func updateCaptureLimit(_ limit: Int?, session: String) async throws -> Bool {
        let body = try JSONEncoder().encode(CaptureLimit(limit))
        let data = try await request("api/sessions/" + Self.checkedID(session) + "/stream", method: "POST", body: body, timeout: 4)
        return CaptureLimit.acknowledged(data)
    }

    public func selectDisplay(_ id: String, session: String) async throws {
        let body = try JSONEncoder().encode(["displayId": id])
        _ = try await request("api/sessions/" + Self.checkedID(session) + "/display", method: "POST", body: body)
    }

    public func clipboardText() async throws -> String {
        struct Clipboard: Decodable { let text: String }
        let data = try await request("api/clipboard", timeout: 4)
        return try JSONDecoder().decode(Clipboard.self, from: data).text
    }

    public func setClipboardText(_ text: String) async throws {
        let body = try JSONEncoder().encode(["text": text])
        _ = try await request("api/clipboard", method: "POST", body: body, timeout: 4)
    }

    public func exchange(_ offer: Offer) async throws -> Answer {
        let data = try await request("api/offer", method: "POST", body: JSONEncoder().encode(offer))
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        _ = try Self.checkedID(answer.sessionID)
        return answer
    }

    public func negotiateAudio(session: String, offer: String) async throws -> String {
        struct Reply: Decodable { let sdp: String }
        let payload = try JSONEncoder().encode(["sdp": offer])
        let data = try await request("api/sessions/" + Self.checkedID(session) + "/audio", method: "POST", body: payload, timeout: 6)
        return try JSONDecoder().decode(Reply.self, from: data).sdp
    }

    public func close(_ id: String) async {
        _ = try? await request("api/sessions/" + Self.checkedID(id), method: "DELETE")
    }
}

extension SignalingClient {
    public func formattedPaste(_ text: String, html: String) async throws {
        let content = try JSONEncoder().encode(["text": text, "html": html])
        do { _ = try await request("api/clipboard", method: "POST", body: content, timeout: 5) }
        catch is UnsupportedOption {
            try Task.checkCancellation()
            try await setClipboardText(text)
        }
    }

    public func dropTarget(_ point: DropPoint) async -> TransferDestination {
        guard let data = try? await request("api/drop-target", method: "POST", body: JSONEncoder().encode(point), timeout: 2),
              let place = try? JSONDecoder().decode(TransferDestination.self, from: data),
              place.validApp || place.kind == "desktop" || (place.kind == "folder" && place.path?.hasPrefix("/") == true)
        else { return .downloads }
        return place
    }

    public enum DropResult: Equatable { case done, pending, manual }
    public func dropFiles(_ paths: [String], at point: DropPoint) async throws -> DropResult {
        struct Delivery: Encodable {
            var files: [String]
            var paste = true
            var x, y: Double
            var display: String
        }
        struct Reply: Decodable { var pasted, dropped, pending: Bool? }
        let delivery = Delivery(files: paths, x: point.x, y: point.y, display: point.display)
        let data = try await request("api/clipboard", method: "POST", body: JSONEncoder().encode(delivery))
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        if reply.pending == true { return .pending }
        return (reply.pasted == true || reply.dropped == true) ? .done : .manual
    }

    public func setFiles(_ paths: [String]) async throws {
        _ = try await request("api/clipboard", method: "POST", body: JSONEncoder().encode(["files": paths]))
    }

}
