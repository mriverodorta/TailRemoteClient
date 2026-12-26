import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class Signaling: DisplayAPI {
    // Only coalesce overlapping observations on this authenticated client.
    // Ownership changes, authorization and cleanup always request fresh state.
    @MainActor private var observing: Task<Host, Error>?
    @MainActor func liveStatus() async throws -> Host {
        if let observing { return try await observing.value }
        let task = Task { try await status(timeout: 2) }
        observing = task
        defer { observing = nil }
        return try await task.value
    }

    private let base: URL
    private let pair: LANPair?
    private let http: URLSession
    nonisolated var isLAN: Bool { base.scheme == "http" }
    private static let https = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    nonisolated private static let discovery: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    enum Service: Sendable { case confirmed, needsEvidence, unavailable }

    nonisolated static func service(_ data: Data, status: Int, direct: Bool) -> Service {
        struct Identity: Decodable {
            let service: String?
            let authRequired: Bool?
        }
        guard let reply = try? JSONDecoder().decode(Identity.self, from: data) else { return .unavailable }
        if direct && status == 401 && reply.authRequired == true && reply.service == nil { return .needsEvidence }
        return (status == 200 || (direct && status == 401 && reply.authRequired == true))
            && reply.service == "tailremote" ? .confirmed : .unavailable
    }

    nonisolated static func probe(_ device: FoundComputer) async -> Service {
        let base: URL
        if let tail = device.tail {
            base = tail.url
        } else if let lan = device.direct, LANAddress(lan.ip, port: lan.port) == lan {
            base = lan.url
        } else { return .unavailable }
        let request = URLRequest(url: base.appendingPathComponent("api/device"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        guard let (data, response) = try? await discovery.data(for: request),
              let http = response as? HTTPURLResponse else { return .unavailable }
        return service(data, status: http.statusCode, direct: device.tail == nil)
    }

    // Called immediately before pairing or authentication. Do not use UI caches here.
    nonisolated static func isListening(_ device: FoundComputer) async -> Bool {
        await probe(device) != .unavailable
    }

    // Use the same short, uncached, credential-free checks as Discover. Status
    // also tells us the current direct listener when the LAN address changed.
    nonisolated static func discoveryStatus(_ endpoint: Endpoint) async -> Host? {
        let request = URLRequest(url: endpoint.url.appendingPathComponent("api/status"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        guard let (data, response) = try? await discovery.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Host.self, from: data)
    }

    init(endpoint: Endpoint) {
        pair = nil
        base = endpoint.url
        http = Self.https
    }

    init(lan: LANPair) {
        pair = lan
        base = lan.address.url
        // Keep each host's HttpOnly cookie in its own temporary session.
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        http = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { if isLAN { http.invalidateAndCancel() } }

    struct InvalidPasscode: Error {}
    func authenticate(_ passcode: String) async throws {
        guard isLAN else { throw ViewerError("Select a LAN computer first.") }
        let payload = try JSONEncoder().encode(["token": passcode])
        _ = try await request("api/auth", method: "POST", body: payload, timeout: 3)
    }

    func peers() async throws -> [TailPeer] {
        try JSONDecoder().decode([TailPeer].self, from: await request("api/peers", timeout: 4))
    }

    func validNetwork() async -> Bool {
        guard let pair else { return true }
        return await LANPair.resolve(pair.address, tail: pair.tail) == pair
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil,
                         timeout: TimeInterval = 12) async throws -> Data {
        if !(await validNetwork()) {
            throw ViewerError("The local network changed. Reconnect to the computer.")
        }
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            switch status {
            case 401 where path == "api/auth": throw InvalidPasscode()
            case 401 where isLAN, 403 where isLAN: throw ViewerError("TailRemote denied LAN access. Check Direct Network on the host.")
            case 401, 403: throw ViewerError("Access denied. Check Tailscale access to this computer.")
            case 409 where path.hasPrefix("api/displays"):
                throw ViewerError("The remote display is busy. Try again in a moment.")
            case 409: throw ViewerError("The host cannot accept this session. Check for a connection in the opposite direction.")
            default: throw ViewerError("The host returned HTTP \(status). Check the TailRemote address and host version.")
            }
        }
        return data
    }

    func status() async throws -> Host { try await status(timeout: 12) }

    func status(timeout: TimeInterval) async throws -> Host {
        try JSONDecoder().decode(Host.self, from: await request("api/status", timeout: timeout))
    }

    func configureVirtual(_ mode: ScreenMode, create: Bool) async throws -> Host.Display {
        let path = create ? "api/displays" : "api/displays/virtual/mode"
        let data = try await request(path, method: "POST", body: JSONEncoder().encode(mode))
        return try JSONDecoder().decode(Host.Display.self, from: data)
    }

    func resetVirtual(remove: Bool) async throws {
        if remove {
            _ = try await request("api/displays/virtual", method: "DELETE")
        } else {
            _ = try await request("api/displays/virtual/mode", method: "POST",
                                  body: JSONEncoder().encode(["restore": true]))
        }
    }

    func updateCaptureLimit(_ limit: Int?, session: String) async throws -> Bool {
        let body = try JSONEncoder().encode(CaptureLimit(limit))
        let data = try await request("api/sessions/" + session + "/stream", method: "POST", body: body, timeout: 4)
        return CaptureLimit.acknowledged(data)
    }

    func selectDisplay(_ id: String, session: String) async throws {
        let body = try JSONEncoder().encode(["displayId": id])
        _ = try await request("api/sessions/" + session + "/display", method: "POST", body: body)
    }

    func clipboardText() async throws -> String {
        struct Clipboard: Decodable { let text: String }
        let data = try await request("api/clipboard", timeout: 4)
        return try JSONDecoder().decode(Clipboard.self, from: data).text
    }

    func setClipboardText(_ text: String) async throws {
        let body = try JSONEncoder().encode(["text": text])
        _ = try await request("api/clipboard", method: "POST", body: body, timeout: 4)
    }

    func exchange(_ offer: Offer) async throws -> Answer {
        let data = try await request("api/offer", method: "POST", body: JSONEncoder().encode(offer))
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        guard answer.sessionID.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#, options: .regularExpression) != nil else {
            throw ViewerError("The server returned an invalid session identifier.")
        }
        return answer
    }

    func negotiateAudio(session: String, offer: String) async throws -> String {
        struct Reply: Decodable { let sdp: String }
        let payload = try JSONEncoder().encode(["sdp": offer])
        let data = try await request("api/sessions/" + session + "/audio", method: "POST", body: payload, timeout: 6)
        return try JSONDecoder().decode(Reply.self, from: data).sdp
    }

    func close(_ id: String) async {
        _ = try? await request("api/sessions/" + id, method: "DELETE")
    }
}
