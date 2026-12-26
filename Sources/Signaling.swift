import Foundation
@_spi(FileTransfer) import TailRoveCore

typealias Signaling = TailRoveCore.SignalingClient

extension Signaling: DisplayAPI {
    convenience init(lan: LANPair) {
        self.init(lan: lan.address) {
            await LANPair.resolve(lan.address, tail: lan.tail) == lan
        }
    }

    nonisolated static func probe(_ device: FoundComputer) async -> Service {
        return await probe(tail: device.tail, direct: device.direct)
    }

    // Called immediately before pairing or authentication. Do not use UI caches here.
    nonisolated static func isListening(_ device: FoundComputer) async -> Bool {
        await probe(device) != .unavailable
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
        let marker = "0083;" + String(Int(Date().timeIntervalSince1970), radix: 16) + ";TailRove;" + UUID().uuidString
        guard marker.withCString({ setxattr(temporary.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }) == 0 else {
            throw ViewerError("Could not mark the file as a download.")
        }
        // Copy without replacing existing files, including links.
        try await Task.detached(priority: .utility) {
            try FileManager.default.copyItem(at: temporary, to: destination)
        }.value
    }
}
