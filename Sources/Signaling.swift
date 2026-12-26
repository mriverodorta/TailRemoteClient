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

    #if VIEWER_TESTS
    init(loopback port: UInt16) {
        pair = nil
        base = URL(string: "http://127.0.0.1:\(port)")!
        http = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    }
    #endif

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

    enum Refusal: LocalizedError {
        case reverse, locked, conflict, denied, rateUnsupported, permission
        var errorDescription: String? {
            switch self {
            case .reverse: "The other computer is controlling this Mac."
            case .locked: "The remote session is locked. Unlock the host and reconnect."
            case .conflict: "The host cannot accept this session right now."
            case .denied: "Access denied. Check Tailscale access to this computer."
            case .permission: "Check screen recording and input permissions on the remote computer."
            case .rateUnsupported: "This server does not support live rate changes."
            }
        }
        static func parse(_ data: Data) -> Self? {
            struct Reply: Decodable { let code: String }
            switch (try? JSONDecoder().decode(Reply.self, from: data))?.code {
            case "reverse-control": return .reverse
            case "session-locked": return .locked
            case "permission-denied", "screen-recording-denied": return .permission
            default: return nil
            }
        }
    }
    struct InvalidPasscode: Error {}
    private struct UnsupportedOption: Error {}
    struct UnsupportedOffer: LocalizedError {
        var errorDescription: String? { "The host rejected the requested video configuration." }
    }
    func authenticate(_ passcode: String) async throws {
        guard isLAN else { throw ViewerError("Select a LAN computer first.") }
        let payload = try JSONEncoder().encode(["token": passcode])
        _ = try await request("api/auth", method: "POST", body: payload, timeout: 3)
    }

    func peers(force: Bool = false) async throws -> [TailPeer] {
        try JSONDecoder().decode([TailPeer].self, from: await request("api/peers", timeout: force ? 10 : 4,
                                                                    refresh: force))
    }

    func validNetwork() async -> Bool {
        guard let pair else { return true }
        return await LANPair.resolve(pair.address, tail: pair.tail) == pair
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

    func status() async throws -> Host { try await status(timeout: 12) }

    func status(timeout: TimeInterval) async throws -> Host {
        try JSONDecoder().decode(Host.self, from: await request("api/status", timeout: timeout))
    }

    @MainActor var virtualRefresh = 60

    func setPhysical(_ display: Host.Display, to mode: ScreenMode?, session: String) async throws -> Host.Display {
        let current = try await status()
        guard current.sessions?.map(\.id) == [session],
              let row = current.displays.first(where: { $0.id == display.id }),
              row.id.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#, options: .regularExpression) != nil,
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

    func wake(_ peer: Host.WakePeer) async throws {
        guard !isLAN, try await status(timeout: 4).wakeablePeers?.peers.contains(where: {
            $0.id == peer.id && $0.mac == peer.mac && $0.broadcast == peer.broadcast && $0.name == peer.name
        }) == true else { throw ViewerError("The computer is no longer available to wake.") }
        let body = try JSONEncoder().encode(["mac": peer.mac, "broadcast": peer.broadcast])
        _ = try await request("api/wake", method: "POST", body: body, timeout: 5)
    }

    func configureVirtual(_ mode: ScreenMode, create: Bool) async throws -> Host.Display {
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

    func resetVirtual(remove: Bool) async throws {
        if remove {
            _ = try await request("api/displays/virtual", method: "DELETE")
        } else {
            _ = try await request("api/displays/virtual/mode", method: "POST",
                                  body: JSONEncoder().encode(["restore": true]))
        }
    }

    func updateStream(_ target: StreamTarget, session: String) async throws {
        _ = try await request("api/sessions/" + session + "/stream", method: "POST",
                              body: JSONEncoder().encode(target), timeout: 3)
    }

    func encoderStats(_ session: String) async throws -> EncoderStats {
        let data = try await request("api/sessions/" + session + "/stats", timeout: 2)
        return try JSONDecoder().decode(EncoderStats.self, from: data)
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

extension Signaling {
    func formattedPaste(_ text: String, html: String) async throws {
        let content = try JSONEncoder().encode(["text": text, "html": html])
        do { _ = try await request("api/clipboard", method: "POST", body: content, timeout: 5) }
        catch is UnsupportedOption {
            try Task.checkCancellation()
            try await setClipboardText(text)
        }
    }

    func dropTarget(_ point: DropPoint) async -> TransferDestination {
        guard let data = try? await request("api/drop-target", method: "POST", body: JSONEncoder().encode(point), timeout: 2),
              let place = try? JSONDecoder().decode(TransferDestination.self, from: data),
              place.validApp || place.kind == "desktop" || (place.kind == "folder" && place.path?.hasPrefix("/") == true)
        else { return .downloads }
        return place
    }

    enum DropResult: Equatable { case done, pending, manual }
    func dropFiles(_ paths: [String], at point: DropPoint) async throws -> DropResult {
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

    func setFiles(_ paths: [String]) async throws {
        _ = try await request("api/clipboard", method: "POST", body: JSONEncoder().encode(["files": paths]))
    }

    private func transferRequest(_ action: String) async throws -> URLRequest {
        try Task.checkCancellation()
        guard await validNetwork() else { throw ViewerError("The network changed. Reconnect first.") }
        var req = URLRequest(url: base.appendingPathComponent("api/files/" + action), timeoutInterval: 45)
        req.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        return req
    }

    struct RejectedUpload: Error {}
    func upload(_ item: SendItem, to place: TransferDestination, progress: TransferProgress,
                beforeSending: @MainActor @Sendable () async throws -> Void = {}) async throws -> String {
        struct Result: Decodable { let path: String; let size: Int64 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var snapshot: URL?
        if !item.directory {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { if !item.directory { try? FileManager.default.removeItem(at: folder) } }
        if !item.directory {
            let copying = Task.detached(priority: .utility) { try item.snapshot(in: folder) }
            snapshot = try await withTaskCancellationHandler { try await copying.value } onCancel: { copying.cancel() }
        }
        try Task.checkCancellation()
        try await beforeSending()
        var req = try await transferRequest("upload")
        try item.validate()
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(place.kind, forHTTPHeaderField: "X-Destination")
        req.setValue(item.identifier, forHTTPHeaderField: "X-Transfer-Id")
        if item.directory { req.setValue("directory", forHTTPHeaderField: "X-Entry-Type") }
        func header(_ text: String, _ name: String) {
            req.setValue(text.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: name)
        }
        header(item.url.lastPathComponent, "X-Filename")
        header(item.relative, "X-Relative-Path")
        if let path = place.path { header(path, "X-Destination-Path") }
        let result: (Data, URLResponse)
        if let snapshot {
            result = try await http.upload(for: req, fromFile: snapshot, delegate: progress)
        } else {
            result = try await http.upload(for: req, from: Data(), delegate: progress)
        }
        if let status = (result.1 as? HTTPURLResponse)?.statusCode, [400,403,413,422,429].contains(status) {
            throw RejectedUpload()
        }
        guard (result.1 as? HTTPURLResponse)?.statusCode == 200,
              let reply = try? JSONDecoder().decode(Result.self, from: result.0), reply.size == item.size,
              !reply.path.isEmpty else { throw ViewerError("The host could not save the item. Check transfer support and permissions.") }
        return reply.path
    }

    func download(_ file: RemoteFile, into folder: URL, progress: TransferProgress) async throws {
        var req = try await transferRequest("download")
        req.url?.append(queryItems: [.init(name: "token", value: file.token)])
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporary, response) = try await http.download(for: req, delegate: progress)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200, RemoteFile.safe(file.name),
              try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(file.size) else {
            throw ViewerError("The remote file changed or is unavailable. Copy it again.")
        }
        let destination = folder.appendingPathComponent(file.name)
        let marker = "0083;" + String(Int(Date().timeIntervalSince1970), radix: 16) + ";TailRemote Client;" + UUID().uuidString
        guard marker.withCString({ setxattr(temporary.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }) == 0 else {
            throw ViewerError("Could not mark the file as a download.")
        }
        // Copy without replacing existing files, including links.
        try await Task.detached(priority: .utility) {
            try FileManager.default.copyItem(at: temporary, to: destination)
        }.value
    }
}
