import Darwin
import Foundation

// Bind every confirmed selection to its original filesystem object.
struct TransferIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified, changed: timespec
    let directory: Bool

    static func == (a: Self, b: Self) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size && a.directory == b.directory &&
        a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
        a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
    }
    init(_ url: URL, descriptor: Int32? = nil) throws {
        var s = stat()
        let result = descriptor.map { fstat($0, &s) } ?? lstat(url.path, &s)
        let kind = s.st_mode & S_IFMT
        guard result == 0, kind == S_IFREG || kind == S_IFDIR else { throw SendItem.changed }
        device = s.st_dev
        inode = s.st_ino
        size = s.st_size
        directory = kind == S_IFDIR
        modified = s.st_mtimespec
        changed = s.st_ctimespec
    }
}

public struct SendItem: Sendable {
    public let url: URL
    public let relative: String
    public let directory: Bool
    public let size: Int64
    public let identifier: String

    let identity: TransferIdentity
    static var changed: ViewerError { ViewerError("The selection changed or contains a link. Select the files again to confirm.") }

    public func validate() throws {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
              try TransferIdentity(url) == identity, directory == identity.directory,
              directory || identity.size == size else { throw Self.changed }
    }

    // URLSession reopens files by path. Hand it a private snapshot instead of
    // reopening a selection that may have changed after the confirmation.
    func snapshot(in folder: URL) throws -> URL {
        try validate()
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Self.changed }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard try TransferIdentity(url, descriptor: fd) == identity else { throw Self.changed }
        let output = folder.appendingPathComponent("payload")
        let dest = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard dest >= 0 else { throw ViewerError("Could not prepare a private transfer copy.") }
        let writer = FileHandle(fileDescriptor: dest, closeOnDealloc: true)
        defer { try? writer.close() }
        var left = size
        while left > 0 {
            try Task.checkCancellation()
            guard let bytes = try input.read(upToCount: Int(min(left, 1_048_576))), !bytes.isEmpty else { throw Self.changed }
            try writer.write(contentsOf: bytes)
            left -= Int64(bytes.count)
        }
        try writer.close()
        guard try TransferIdentity(url, descriptor: fd) == identity else { throw Self.changed }
        try validate()
        return output
    }

    public static func collect(_ urls: [URL]) throws -> [Self] {
        var items = [Self]()
        var remaining = Int64.max
        func add(_ url: URL, path: String, id: String) throws {
            try Task.checkCancellation()
            guard url.isFileURL, RemoteFile.safe(url.lastPathComponent), path.utf8.count <= 1024, path.split(separator: "/").count <= 32, items.count < 10000 else {
                throw ViewerError("Choose up to 10,000 visible files with supported names and paths.")
            }
            let v = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isPackageKey])
            let directory = v.isDirectory == true
            let size = directory ? 0 : Int64(v.fileSize ?? -1)
            guard size >= 0, size <= remaining, v.isPackage != true else { throw ViewerError("Compress packages before sending.") }
            let item = Self(url: url, relative: path, directory: directory, size: size, identifier: id,
                                identity: try TransferIdentity(url))
            try item.validate()
            remaining -= size
            items.append(item)
            if directory {
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                    try add(child, path: path + "/" + child.lastPathComponent, id: id)
                }
            }
        }
        for url in urls { try add(url, path: url.lastPathComponent, id: UUID().uuidString) }
        guard !items.isEmpty else { throw ViewerError("Select a file first.") }
        return items
    }
}

// URLSession streams from disk. Refuse redirects even for per-task delegates.
public final class TransferProgress: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let update: @Sendable (Int64) -> Void
    public init(limit: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.limit = limit
        self.update = update
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                           totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesSent > limit { task.cancel() } else { update(totalBytesSent) }
    }
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
        else { update(totalBytesWritten) }
    }
}

public enum TransferSpace {
    static func fits(total: Int64, largest: Int64, destination: Int64?, temporary: Int64?, shared: Bool) -> Bool {
        if let destination {
            guard destination >= total, !shared || destination - total >= largest else { return false }
        }
        return temporary.map { $0 >= largest } ?? true
    }

    public static func check(folder: URL, total: Int64, largest: Int64) throws {
        let temporary = FileManager.default.temporaryDirectory
        func free(_ url: URL) -> Int64? {
            try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        }
        let shared = try TransferIdentity(folder.resolvingSymlinksInPath()).device ==
            TransferIdentity(temporary.resolvingSymlinksInPath()).device
        guard fits(total: total, largest: largest, destination: free(folder), temporary: free(temporary), shared: shared) else {
            #if os(macOS)
            throw ViewerError("Check free space on the destination and this Mac’s temporary volume.")
            #else
            throw ViewerError("Check free space on the destination and this device.")
            #endif
        }
    }
}

// Check the local session on every item and the remote session at bounded intervals,
// including after a slow snapshot or a confirmation sheet.
@MainActor public final class TransferCheckpoint {
    private let expected: String?
    private var checked: ContinuousClock.Instant?
    private let current: () -> String?
    private let verify: () async throws -> Void

    public init(current: @escaping () -> String?, verify: @escaping () async throws -> Void) {
        self.current = current
        self.verify = verify
        expected = current()
    }

    public func check(at now: ContinuousClock.Instant = .now, force: Bool = false) async throws {
        try Task.checkCancellation()
        guard let expected, current() == expected else { throw CancellationError() }
        if !force, let checked, now - checked < .seconds(4) { return }
        try await verify()
        try Task.checkCancellation()
        guard current() == expected else { throw CancellationError() }
        checked = now
    }
}

extension SignalingClient {
    private func transferRequest(_ action: String) async throws -> URLRequest {
        try Task.checkCancellation()
        guard await validNetwork() else { throw ViewerError("The network changed. Reconnect first.") }
        var req = URLRequest(url: base.appendingPathComponent("api/files/" + action), timeoutInterval: 45)
        req.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        return req
    }

    public struct RejectedUpload: Error {}
    public func upload(_ item: SendItem, to place: TransferDestination, progress: TransferProgress,
                       beforeSending: @MainActor @Sendable () async throws -> Void = {}) async throws -> String {
        guard progress.limit == item.size, ["folder", "desktop", "downloads", "clipboard"].contains(place.kind) else {
            throw ViewerError("Invalid upload destination or size.")
        }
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

    public func download(_ file: RemoteFile, into folder: URL, progress: TransferProgress) async throws {
        guard folder.isFileURL, RemoteFile.safe(file.name), file.size > 0, progress.limit == file.size,
              !file.token.isEmpty else {
            throw ViewerError("The remote file changed or is unavailable. Copy it again.")
        }
        var req = try await transferRequest("download")
        req.url?.append(queryItems: [.init(name: "token", value: file.token)])
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporary, response) = try await http.download(for: req, delegate: progress)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(file.size) else {
            throw ViewerError("The remote file changed or is unavailable. Copy it again.")
        }
        try await Self.deliver(to: folder.appendingPathComponent(file.name), size: file.size) { staged in
            try await Task.detached(priority: .utility) {
                try FileManager.default.copyItem(at: temporary, to: staged)
            }.value
        }
    }

    // Stage on the destination volume. A slow cross-volume copy can finish
    // after cancellation, but must never expose a partial or canceled file.
    static func deliver(to destination: URL, size: Int64, copy: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let folder = destination.deletingLastPathComponent()
            .appendingPathComponent(".tailrove-" + UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let staged = folder.appendingPathComponent("download")
        try await copy(staged)
        try Task.checkCancellation()
        let result = try TransferIdentity(staged)
        guard !result.directory, result.size == size else {
            throw ViewerError("The download was incomplete. Try again.")
        }
        #if os(macOS)
        let marker = "0083;" + String(Int(Date().timeIntervalSince1970), radix: 16) + ";TailRove;" + UUID().uuidString
        guard marker.withCString({ setxattr(staged.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }) == 0 else {
            throw ViewerError("Could not mark the file as a download.")
        }
        #endif
        try Task.checkCancellation()
        // A check followed by an ordinary rename could replace a file created
        // during the copy. Refuse publication if exclusive rename is unavailable.
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ViewerError("A file with this name already exists.") }
            throw ViewerError("Could not safely save the download. Choose a different folder.")
        }
    }
}
