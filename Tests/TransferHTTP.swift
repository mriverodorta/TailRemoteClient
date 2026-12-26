import TailRoveCore
import Foundation
import Network

// Exercise URLSession's actual streaming, file handling and cancellation on loopback only.
private enum TransferFixture {
    static func respond(_ connection: NWConnection, prefix: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { chunk, _, ended, error in
            guard let chunk, error == nil, prefix.count + chunk.count < 32768 else { connection.cancel(); return }
            let bytes = prefix + chunk
            let request = String(decoding: bytes, as: UTF8.self)
            guard let split = request.range(of: "\r\n\r\n"),
                  !request.hasPrefix("POST /api/files/upload") || request[split.upperBound...].count >= 4
            else {
                if ended { connection.cancel() } else { respond(connection, prefix: bytes) }
                return
            }
            let status: Int
            let body: String
            if request.hasPrefix("POST /api/files/upload"), request.hasSuffix("test"),
               request.lowercased().contains("x-destination: clipboard") {
                status = 200
                body = #"{"path":"staged","size":4}"#
            } else if request.hasPrefix("GET /api/files/download?token=fresh ") {
                status = 200
                body = "test"
            } else if request.hasPrefix("GET /api/files/download?token=slow ") {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { connection.cancel() }
                return
            } else if request.hasPrefix("POST /api/drop-target") {
                status = 200
                body = #"{"kind":"app","label":"Preview"}"#
            } else if request.hasPrefix("POST /api/clipboard") {
                status = 200
                body = #"{"pending":true}"#
            } else if request.hasPrefix("GET /api/peers?refresh=1 ") {
                status = 200
                body = #"[{"url":"test","id":"peer1","name":"Example","available":false,"canWake":true}]"#
            } else {
                status = 422
                body = ""
            }
            let header = "HTTP/1.1 \(status) Response\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((header + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

@MainActor func checkTransferHTTP() async throws {
    try checkSignalingPrivacy()
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let server = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "viewer.tests.transfer")
    server.newConnectionHandler = { connection in
        connection.start(queue: queue)
        TransferFixture.respond(connection)
    }
    server.start(queue: queue)
    defer { server.cancel() }
    for _ in 0..<100 where (server.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    guard let port = server.port, port.rawValue > 0 else { throw ViewerError("Local test listener unavailable") }
    let api = SignalingClient(loopback: port.rawValue)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("viewer-http-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let good = root.appendingPathComponent("send")
    let bad = root.appendingPathComponent("reject")
    try Data("test".utf8).write(to: good)
    try Data("nope".utf8).write(to: bad)
    let progress = TransferProgress(limit: 4, update: { _ in })
    let batch = try SendItem.collect([good,bad])
    let wrongLimit = TransferProgress(limit: 5, update: { _ in })
    guard (try? await api.upload(batch[0], to: .clipboard, progress: wrongLimit)) == nil,
          (try? await api.upload(batch[0], to: .init(kind: "unknown"), progress: progress)) == nil else {
        throw ViewerError("Accepted an invalid upload limit or destination")
    }
    do {
        _ = try await api.upload(batch[0], to: .clipboard, progress: progress) { throw CancellationError() }
        throw ViewerError("Uploaded despite a canceled confirmation")
    } catch is CancellationError {}
    guard try await api.upload(batch[0], to: .clipboard, progress: progress) == "staged" else {
        throw ViewerError("Failed to upload first file")
    }
    do {
        _ = try await api.upload(batch[1], to: .clipboard, progress: progress)
        throw ViewerError("Partial batch should have stopped")
    } catch is SignalingClient.RejectedUpload {}
    let point = DropPoint(Point(x: 1, y: 2), display: "second")
    guard await api.dropTarget(point) == TransferDestination(kind: "app", appName: "Preview"),
          try await api.dropFiles(["staged"], at: point) == .pending,
          try await api.peers(force: true).first?.wakeID == "peer1" else { throw ViewerError("Drop or refresh protocol") }
    let file = RemoteFile(name: "received", token: "fresh", size: 4)
    guard (try? await api.download(file, into: root, progress: wrongLimit)) == nil else {
        throw ViewerError("Accepted an invalid download limit")
    }
    try await api.download(file, into: root, progress: progress)
    let result = root.appendingPathComponent(file.name)
    guard try Data(contentsOf: result) == Data("test".utf8),
          getxattr(result.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 else { throw ViewerError("Missing quarantine") }
    try Data("original".utf8).write(to: result)
    let stale = RemoteFile(name: "stale", token: "expired", size: 4)
    guard (try? await api.download(file, into: root, progress: progress)) == nil,
          try Data(contentsOf: result) == Data("original".utf8),
          (try? await api.download(stale, into: root, progress: progress)) == nil else { throw ViewerError("Collision or stale token") }
    let canceled = Task {
        try await api.download(.init(name: "cancelled", token: "slow", size: 4), into: root, progress: progress)
    }
    try await Task.sleep(for: .milliseconds(60))
    canceled.cancel()
    guard (try? await canceled.value) == nil, try fm.contentsOfDirectory(atPath: root.path).count == 3 else {
        throw ViewerError("Cancelled download created a file")
    }
    print("HTTP upload, partial batch, download, collision, quarantine, stale token, cancellation, pending drop and peer refresh passed")
}
