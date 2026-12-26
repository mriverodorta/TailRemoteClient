import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ClipboardImage {
    static func write(_ image: Data, to url: URL) throws {
        let failure = ViewerError("Cannot prepare this clipboard image.")
        guard let input = CGImageSourceCreateWithData(image as CFData, nil),
              let meta = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = meta[kCGImagePropertyPixelWidth] as? Int,
              let height = meta[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { throw failure }
        if CGImageSourceGetType(input) as String? == UTType.png.identifier {
            try image.write(to: url)
        } else {
            guard let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil),
                  let frame = CGImageSourceCreateImageAtIndex(input, 0, nil) else { throw failure }
            CGImageDestinationAddImage(out, frame, nil)
            guard CGImageDestinationFinalize(out) else { throw failure }
        }
    }
}

struct RemoteFile: Equatable {
    let name, token: String
    let size: Int64

    static func safe(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 255 &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    static func decode(_ packet: Data) -> [Self]? {
        guard packet.count <= 65536, packet.first == 0x13 else { return nil }
        var rest = packet.dropFirst()
        func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let width = MemoryLayout<T>.size
            guard rest.count >= width else { return nil }
            defer { rest = rest.dropFirst(width) }
            return T(littleEndian: rest.withUnsafeBytes { $0.loadUnaligned(as: type) })
        }
        func string() -> String? {
            guard let length = read(UInt16.self), length > 0, length <= rest.count else { return nil }
            defer { rest = rest.dropFirst(Int(length)) }
            return String(data: rest.prefix(Int(length)), encoding: .utf8)
        }
        guard let count = read(UInt16.self), (1...16).contains(count) else { return nil }
        var result = [Self]()
        var remaining = Int64.max
        for _ in 0..<count {
            guard let size = read(Int64.self), size > 0, size <= remaining,
                  let token = string(), UUID(uuidString: token) != nil,
                  let name = string(), safe(name) else { return nil }
            remaining -= size
            result.append(Self(name: name, token: token, size: size))
        }
        return rest.isEmpty ? result : nil
    }
}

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

struct SendItem: Sendable {
    let url: URL
    let relative: String
    let directory: Bool
    let size: Int64
    let identifier: String

    let identity: TransferIdentity
    static var changed: ViewerError { ViewerError("The selection changed or contains a link. Select the files again to confirm.") }

    func validate() throws {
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

    static func collect(_ urls: [URL]) throws -> [Self] {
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

struct DropPoint: Encodable {
    let x, y: Double
    let display: String
    init(_ point: Point, display: String) {
        x = Double(point.x) / 65535
        y = Double(point.y) / 65535
        self.display = display
    }
}

struct TransferDestination: Decodable, Equatable {
    enum CodingKeys: String, CodingKey { case kind, path, appName = "label" }
    let kind: String
    var path: String?
    var appName: String?
    var validApp: Bool {
        guard kind == "app", let appName else { return false }
        return RemoteFile.safe(appName)
    }
    static let downloads = Self(kind: "downloads")
    static let clipboard = Self(kind: "clipboard")
    var label: String {
        switch kind {
        case "folder": return path ?? "Downloads"
        case "desktop": return "Desktop"
        case "app": return appName ?? "Application"
        case "clipboard": return "the remote clipboard"
        default: return "Downloads"
        }
    }
}

// URLSession streams from disk. Refuse redirects even for per-task delegates.
final class TransferProgress: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let update: @Sendable (Int64) -> Void
    init(limit: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.limit = limit
        self.update = update
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesSent > limit { task.cancel() } else { update(totalBytesSent) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
        else { update(totalBytesWritten) }
    }
}

enum TransferSpace {
    static func fits(total: Int64, largest: Int64, destination: Int64?, temporary: Int64?, shared: Bool) -> Bool {
        if let destination {
            guard destination >= total, !shared || destination - total >= largest else { return false }
        }
        return temporary.map { $0 >= largest } ?? true
    }

    static func check(folder: URL, total: Int64, largest: Int64) throws {
        let temporary = FileManager.default.temporaryDirectory
        func free(_ url: URL) -> Int64? {
            try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        }
        let shared = try TransferIdentity(folder.resolvingSymlinksInPath()).device ==
            TransferIdentity(temporary.resolvingSymlinksInPath()).device
        guard fits(total: total, largest: largest, destination: free(folder), temporary: free(temporary), shared: shared) else {
            throw ViewerError("Check free space on the destination and this Mac’s temporary volume.")
        }
    }
}

// Check the local session on every item and the remote session at bounded intervals,
// including after a slow snapshot or a confirmation sheet.
@MainActor final class TransferCheckpoint {
    private let expected: String?
    private var checked: ContinuousClock.Instant?
    private let current: () -> String?
    private let verify: () async throws -> Void

    init(current: @escaping () -> String?, verify: @escaping () async throws -> Void) {
        self.current = current
        self.verify = verify
        expected = current()
    }

    func check(at now: ContinuousClock.Instant = .now, force: Bool = false) async throws {
        try Task.checkCancellation()
        guard let expected, current() == expected else { throw CancellationError() }
        if !force, let checked, now - checked < .seconds(4) { return }
        try await verify()
        try Task.checkCancellation()
        guard current() == expected else { throw CancellationError() }
        checked = now
    }
}

@MainActor final class FileTransfers {
    private let api: Signaling
    private let computer: String
    private let verify: @MainActor () async throws -> Void
    private let sessionID: @MainActor () -> String?
    private var lostFocus = false
    @objc private func applicationResigned() { lostFocus = true }
    private var currentLine: NSTextField?
    private var statusLine: NSTextField?
    private var started: TimeInterval = 0
    private var completed = 0
    private var recent = [String]()
    private var job: Task<Void, Never>?
    private weak var sheet: NSWindow?
    private weak var progress: NSProgressIndicator?
    var busy: Bool { job != nil }
    init(api: Signaling, computer: String, verify: @escaping @MainActor () async throws -> Void,
         sessionID: @escaping @MainActor () -> String?) {
        self.sessionID = sessionID
        self.verify = verify
        self.api = api
        self.computer = computer
    }

    func cancel() {
        job?.cancel()
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }

    private func run(_ desktop: DesktopView, action: @escaping @MainActor (NSWindow) async throws -> String) {
        guard !busy, let window = desktop.window, window.attachedSheet == nil else {
            desktop.showNotice("Finish the current transfer or dialog first.")
            return
        }
        desktop.releaseInput()
        completed = 0
        recent = []
        job = Task { [weak desktop] in
            defer {
                if let sheet { sheet.sheetParent?.endSheet(sheet) }
                sheet = nil
                currentLine = nil
                statusLine = nil
                recent = []
                job = nil
            }
            do {
                let message = try await action(window)
                if !Task.isCancelled { desktop?.showNotice(message) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    desktop?.showNotice("Completed \(completed). " + ((error as? ViewerError)?.message ?? "Transfer stopped. Check permissions and file names."))
                }
            }
        }
    }

    private func confirm(_ title: String, details: String, button: String, in window: NSWindow) async throws {
        try Task.checkCancellation()
        guard window.isVisible, window.attachedSheet == nil else { throw CancellationError() }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details + (api.isLAN ? "\n\nLAN transfers use unencrypted HTTP. Cancel and choose HTTPS in Privacy to require encryption." : "\n\nThis transfer uses Tailscale HTTPS.")
        alert.addButton(withTitle: button).keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = nil
        sheet = alert.window
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { throw CancellationError() }
        sheet = nil
        try Task.checkCancellation()
    }

    private func startProgress(in window: NSWindow, total: Int64) throws {
        try Task.checkCancellation()
        guard window.isVisible, window.attachedSheet == nil else { throw CancellationError() }
        let alert = NSAlert()
        alert.messageText = "Transferring files"
        alert.informativeText = "Cancel stops the remaining transfer. Completed files stay in place."
        let indicator = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 280, height: 16))
        indicator.isIndeterminate = false
        indicator.maxValue = Double(max(1, total))
        let current = NSTextField(labelWithString: "Preparing transfer…")
        let summary = NSTextField(labelWithString: "Calculating speed…")
        let finished = NSTextField(wrappingLabelWithString: "")
        for label in [current, summary, finished] {
            label.lineBreakMode = .byTruncatingMiddle
            label.widthAnchor.constraint(equalToConstant: 280).isActive = true
        }
        finished.maximumNumberOfLines = 3
        finished.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [current, indicator, summary, finished])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        indicator.widthAnchor.constraint(equalToConstant: 280).isActive = true
        stack.frame = NSRect(x: 0, y: 0, width: 280, height: 115)
        alert.accessoryView = stack
        currentLine = current
        statusLine = summary
        recentLine = finished
        if completed == 0 { started = ProcessInfo.processInfo.systemUptime }
        alert.addButton(withTitle: "Cancel")
        sheet = alert.window
        progress = indicator
        alert.beginSheetModal(for: window) { [weak self, alert] response in
            if response == .alertFirstButtonReturn, self?.sheet === alert.window { self?.job?.cancel() }
        }
    }

    private weak var recentLine: NSTextField?
    private func completedItem(_ name: String, bytes: Int64) {
        completed += 1
        recent = Array((recent + ["✓ " + name]).suffix(3))
        recentLine?.stringValue = recent.joined(separator: "\n")
        progress?.doubleValue = Double(bytes)
    }

    private func retryItem(_ name: String, in window: NSWindow, total: Int64, offset: Int64) async throws {
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
        sheet = nil
        try Task.checkCancellation()
        try await confirm("Retry this item?", details: "\(name)\n\(completed) items completed. Only this item will retry before the queue continues.",
                          button: "Retry", in: window)
        try await verify()
        try startProgress(in: window, total: total)
        progress?.doubleValue = Double(offset)
    }

    private func meter(_ size: Int64, offset: Int64) -> TransferProgress {
        let bar = progress
        let label = statusLine, start = started
        return TransferProgress(limit: size) { [weak bar, weak label] bytes in
            Task { @MainActor in
                guard let bar, Double(offset + bytes) >= bar.doubleValue else { return }
                bar.doubleValue = Double(offset + bytes)
                let elapsed = max(0.1, ProcessInfo.processInfo.systemUptime - start)
                let amount = ByteCountFormatter.string(fromByteCount: offset + bytes, countStyle: .file)
                label?.stringValue = amount + String(format: " · %.1f MB/s", Double(offset + bytes) / elapsed / 1e6)
            }
        }
    }

    func send(_ urls: [URL], image: Data? = nil, from desktop: DesktopView, drop: DropPoint? = nil,
              staged: (() -> Void)? = nil) {
        run(desktop) { [self] window in
            var sources = urls
            var staging: URL?
            defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
            if let image {
                let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                staging = dir
                let url = dir.appendingPathComponent("Clipboard.png")
                try await Task.detached(priority: .userInitiated) { try ClipboardImage.write(image, to: url) }.value
                try Task.checkCancellation()
                sources = [url]
            }
            let selected = sources
            let scan = Task.detached(priority: .userInitiated) { try SendItem.collect(selected) }
            let items = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            try await verify()
            let place: TransferDestination
            if let drop { place = await api.dropTarget(drop) } else { place = .clipboard }
            let total = items.reduce(Int64(0)) { $0 + $1.size }
            let names = selected.prefix(4).map(\.lastPathComponent).joined(separator: ", ") + (selected.count > 4 ? "…" : "")
            let amount = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            let whereTo = place.validApp ? place.label + " · " + desktop.displayLabel(drop?.display ?? "") +
                "\nThe host can drop or paste these files into this app." : place.label
            try await confirm("Send to \(computer)?",
                              details: "\(names)\n\(items.count) items · \(amount)\nDestination: \(whereTo)\nHidden items are excluded.",
                              button: "Send", in: window)
            lostFocus = false
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(applicationResigned),
                               name: NSApplication.didResignActiveNotification, object: NSApp)
            defer { center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp) }
            let expected = sessionID()
            let checkpoint = TransferCheckpoint(current: sessionID, verify: verify)
            try await checkpoint.check()
            try startProgress(in: window, total: total)
            var paths = [String]()
            var offset: Int64 = 0
            for item in items {
                try Task.checkCancellation()
                let actual = place.validApp ? TransferDestination.clipboard : place
                let path: String
                while true {
                    currentLine?.stringValue = "\(completed + 1) of \(items.count) · \(item.relative)"
                    do {
                        path = try await api.upload(item, to: actual, progress: meter(item.size, offset: offset)) {
                            try await checkpoint.check()
                        }
                        break
                    } catch is Signaling.RejectedUpload {
                        try await retryItem(item.relative, in: window, total: total, offset: offset)
                    }
                }
                offset += item.size
                completedItem(item.relative, bytes: offset)
                if !item.relative.contains("/") { paths.append(path) }
            }
            if place.validApp, let drop {
                try await verify()
                // The host falls back to its main display for an unknown ID.
                // Verify the live session and screen before probing again.
                let status = try await api.status(timeout: 3)
                guard let expected, sessionID() == expected,
                      status.sessions?.contains(where: { $0.id == expected }) == true else {
                    throw ViewerError("Cannot verify the session. Files staged without pasting.")
                }
                let present = status.displays.contains { $0.id == drop.display }
                let fresh = present ? await api.dropTarget(drop) : .downloads
                try Task.checkCancellation()
                guard !lostFocus, fresh == place, desktop.window === window, window.isVisible, NSApp.isActive,
                      desktop.canDrop(on: drop.display), sheet?.isKeyWindow == true || window.isKeyWindow else {
                    try await api.setFiles(paths)
                    return "Destination changed. Paste manually with ⌘V."
                }
                do {
                    switch try await api.dropFiles(paths, at: drop) {
                    case .done: return "Delivered to \(place.label)."
                    case .pending: return "Drop pending. Check \(place.label) before trying again."
                    case .manual: return "Check \(place.label). Paste manually if needed."
                    }
                } catch {
                    throw ViewerError("Drop unconfirmed. Check the remote app before retrying.")
                }
            }
            if drop == nil {
                try await verify()
                try Task.checkCancellation()
                try await api.setFiles(paths)
                staged?()
                return "Ready on the remote clipboard. Press ⌘V to paste."
            }
            return "Sent to \(place.label)."
        }
    }

    func receive(_ files: [RemoteFile], on desktop: DesktopView) {
        run(desktop) { [self] window in
            try await verify()
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            let names = files.map(\.name).joined(separator: "\n")
            try await confirm("Download from \(computer)?", details: names + "\n" +
                              ByteCountFormatter.string(fromByteCount: total, countStyle: .file),
                              button: "Choose Folder…", in: window)
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Here"
            sheet = panel
            guard await panel.beginSheetModal(for: window) == .OK, let folder = panel.url else { throw CancellationError() }
            sheet = nil
            guard Set(files.map { $0.name.lowercased() }).count == files.count,
                  files.allSatisfy({ !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) })
            else { throw ViewerError("A file has the same name. Choose another folder or copy one at a time.") }
            let checkpoint = TransferCheckpoint(current: sessionID, verify: verify)
            try await checkpoint.check()
            try TransferSpace.check(folder: folder, total: total, largest: files.map(\.size).max() ?? 0)
            try startProgress(in: window, total: total)
            var offset: Int64 = 0
            for file in files {
                var done = false
                while !done {
                    currentLine?.stringValue = "\(completed + 1) of \(files.count) · \(file.name)"
                    try await checkpoint.check()
                    do {
                        try await api.download(file, into: folder, progress: meter(file.size, offset: offset))
                        done = true
                    } catch {
                        try Task.checkCancellation()
                        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(file.name).path) else { throw error }
                        try await retryItem(file.name, in: window, total: total, offset: offset)
                    }
                }
                offset += file.size
                completedItem(file.name, bytes: offset)
            }
            return "Saved to \(folder.lastPathComponent)."
        }
    }
}
