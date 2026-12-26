import AppKit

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

struct SendItem: Sendable {
    let url: URL
    let relative: String
    let directory: Bool
    let size: Int64
    let identifier: String

    func validate() throws {
        let current = URL(fileURLWithPath: url.path)
        let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey, .isDirectoryKey])
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
              values.isSymbolicLink == false,
              directory ? values.isDirectory == true : values.isRegularFile == true && values.fileSize == Int(size)
        else { throw ViewerError("A file changed or contains a link. Choose regular files and folders.") }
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
            let item = Self(url: url, relative: path, directory: directory, size: size, identifier: id)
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

struct TransferDestination: Decodable {
    let kind: String
    var path: String?
    static let downloads = Self(kind: "downloads")
    static let clipboard = Self(kind: "clipboard")
    var label: String {
        switch kind {
        case "folder": return path ?? "Downloads"
        case "desktop": return "Desktop"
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

@MainActor final class FileTransfers {
    private let api: Signaling
    private let computer: String
    private var job: Task<Void, Never>?
    private weak var sheet: NSWindow?
    private weak var progress: NSProgressIndicator?
    var busy: Bool { job != nil }
    init(api: Signaling, computer: String) {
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
        job = Task { [weak desktop] in
            defer {
                if let sheet { sheet.sheetParent?.endSheet(sheet) }
                sheet = nil
                job = nil
            }
            do {
                let message = try await action(window)
                if !Task.isCancelled { desktop?.showNotice(message) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    desktop?.showNotice((error as? ViewerError)?.message ?? "Transfer stopped. Check permissions and file names.")
                }
            }
        }
    }

    private func confirm(_ title: String, details: String, button: String, in window: NSWindow) async throws {
        try Task.checkCancellation()
        guard window.isVisible, window.attachedSheet == nil else { throw CancellationError() }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details + (api.isLAN ? "\n\nLAN transfers use unencrypted HTTP." : "\n\nThis transfer uses Tailscale HTTPS.")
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
        alert.accessoryView = indicator
        alert.addButton(withTitle: "Cancel")
        sheet = alert.window
        progress = indicator
        alert.beginSheetModal(for: window) { [weak self, alert] response in
            if response == .alertFirstButtonReturn, self?.sheet === alert.window { self?.job?.cancel() }
        }
    }

    private func meter(_ size: Int64, offset: Int64) -> TransferProgress {
        let bar = progress
        return TransferProgress(limit: size) { [weak bar] bytes in
            Task { @MainActor in
                if let bar { bar.doubleValue = max(bar.doubleValue, Double(offset + bytes)) }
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
                try image.write(to: url)
                sources = [url]
            }
            let selected = sources
            let scan = Task.detached(priority: .userInitiated) { try SendItem.collect(selected) }
            let items = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            let place: TransferDestination
            if let drop { place = await api.dropTarget(drop) } else { place = .clipboard }
            let total = items.reduce(Int64(0)) { $0 + $1.size }
            let names = selected.prefix(4).map(\.lastPathComponent).joined(separator: ", ") + (selected.count > 4 ? "…" : "")
            let amount = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            try await confirm("Send to \(computer)?",
                              details: "\(names)\n\(items.count) items · \(amount)\nDestination: \(place.label)\nHidden items are excluded.",
                              button: "Send", in: window)
            try startProgress(in: window, total: total)
            var paths = [String]()
            var offset: Int64 = 0
            for item in items {
                try Task.checkCancellation()
                let path = try await api.upload(item, to: place, progress: meter(item.size, offset: offset))
                offset += item.size
                if !item.relative.contains("/") { paths.append(path) }
            }
            if drop == nil {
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
            try startProgress(in: window, total: total)
            var offset: Int64 = 0
            for file in files {
                try await api.download(file, into: folder, progress: meter(file.size, offset: offset))
                offset += file.size
            }
            return "Saved to \(folder.lastPathComponent)."
        }
    }
}
