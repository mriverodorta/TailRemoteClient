import TailRoveCore
import AppKit
import WebRTC

// One instance per connection. Only an explicit remote copy authorizes an
// incoming clipboard update. Never poll the viewing Mac's pasteboard.
@MainActor final class ClipboardSync {
    static let limit = 2 * 1024 * 1024
    private let board: NSPasteboard
    private let read: @MainActor () async throws -> String
    private let write: @MainActor (String) async throws -> Void
    private var remoteChange: Int?
    private struct CopyIntent {
        let count: Int
        let deadline: ContinuousClock.Instant
        let overlap: Bool
        let id = UUID()
    }
    private var pendingCopy: CopyIntent?
    private var fetch: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    var transfers: FileTransfers?
    var writeFormatted: ((String, String) async throws -> Void)?
    private weak var copySource: DesktopView?
    var allowUpload = true
    var allowDownload = true { didSet { if !allowDownload { cancelCopy() } } }
    var onError: ((String) -> Void)?

    init(board: NSPasteboard = .general, read: @escaping @MainActor () async throws -> String,
         write: @escaping @MainActor (String) async throws -> Void) {
        self.board = board
        self.read = read
        self.write = write
    }

    func expectCopy(timeout: Duration = .seconds(3), source: DesktopView? = nil) {
        let overlap = pendingCopy.map { .now < $0.deadline } ?? false
        cancelCopy()
        let count = board.changeCount
        // A fast remote copy/paste must use the original host clipboard, even
        // before the host's next notification or for a non-text selection.
        remoteChange = count
        guard allowDownload else { return }
        copySource = source
        let intent = CopyIntent(count: count, deadline: .now + timeout, overlap: overlap)
        pendingCopy = intent
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: intent.deadline, clock: .continuous) } catch { return }
            guard let self, pendingCopy?.id == intent.id else { return }
            cancelCopy()
            if allowDownload, board.changeCount == intent.count {
                onError?("Remote copy timed out. Copy again to retry.")
            }
        }
    }

    #if VIEWER_TESTS
    func waitForPendingRead() async { await fetch?.value }
    #endif

    func cancelCopy() {
        pendingCopy = nil
        expiry?.cancel()
        expiry = nil
        fetch?.cancel()
        fetch = nil
    }

    var localChange: Int? {
        guard allowUpload else { return nil }
        let count = board.changeCount
        return count == remoteChange ? nil : count
    }

    // File and image staging opens a confirmation sheet. It never generates
    // a delayed paste into a different app after focus has moved.
    func offerTransfer(change: Int, from desktop: DesktopView) -> Bool {
        guard allowUpload, let transfers, board.changeCount == change else { return false }
        let types = board.types ?? []
        guard !types.contains(.init("org.nspasteboard.ConcealedType")),
              !types.contains(.init("org.nspasteboard.TransientType")) else { return false }
        var sources = [URL]()
        var image: Data?
        if types.contains(.fileURL) {
            sources = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !sources.isEmpty else { return false }
        } else if !types.contains(.string), !types.contains(.URL), types.contains(.png) || types.contains(.tiff) {
            image = board.data(forType: .png) ?? board.data(forType: .tiff)
            guard image != nil else { return false }
        } else { return false }
        guard board.changeCount == change else { return false }
        cancelCopy()
        transfers.send(sources, image: image, from: desktop) { [weak self] in
            if self?.board.changeCount == change { self?.remoteChange = change }
        }
        return true
    }

    func upload(change: Int) async throws {
        guard allowUpload else { throw ViewerError("Clipboard upload disabled") }
        try Task.checkCancellation()
        cancelCopy()
        let types = board.types ?? []
        guard !types.contains(.init("org.nspasteboard.ConcealedType")),
              !types.contains(.init("org.nspasteboard.TransientType")) else {
            throw ViewerError("Protected clipboard content stays on this Mac.")
        }
        guard !types.contains(.fileURL),
              let text = board.string(forType: .string) ?? board.string(forType: .URL),
              !text.isEmpty else { throw ViewerError("Copy text or a link to paste it remotely.") }
        guard text.utf8.count <= Self.limit else { throw ViewerError("Clipboard text exceeds 2 MB.") }
        guard board.changeCount == change else { throw ViewerError("Clipboard changed. Paste again.") }
        if let writeFormatted, let html = board.string(forType: .html), !html.isEmpty,
           html.utf8.count + text.utf8.count <= Self.limit {
            guard board.changeCount == change else { throw ViewerError("Clipboard changed. Paste again.") }
            try await writeFormatted(text, html)
        } else {
            try await write(text)
        }
        try Task.checkCancellation()
        remoteChange = change
    }

    func receive(_ data: Data) {
        guard allowDownload, let pendingCopy, ContinuousClock.now < pendingCopy.deadline,
              board.changeCount == pendingCopy.count else { return }
        if data.first == 0x13 {
            cancelCopy()
            if !pendingCopy.overlap, let copySource, let files = RemoteFile.decode(data) {
                transfers?.receive(files, on: copySource)
            }
            return
        }
        if data.first == 0x15 || data == Data([0x12, 1, 0, 0, 0, 0]) {
            fetchLatest(pendingCopy)
            return
        }
        guard data.count >= 6, data.first == 0x12, data[data.startIndex + 1] == 0 else { return }
        let size = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self)) }
        guard size <= 65536, data.count == 6 + Int(size),
              let text = String(data: data.dropFirst(6), encoding: .utf8) else { return }
        if pendingCopy.overlap {
            fetchLatest(pendingCopy)
        } else {
            cancelCopy()
            apply(text, replacing: pendingCopy.count)
        }
    }

    // Notifications lack request IDs. During a burst, coalesce them and ask
    // for the current text instead of assigning an old reply to the last copy.
    private func fetchLatest(_ intent: CopyIntent) {
        fetch?.cancel()
        fetch = Task { [weak self, read] in
            do {
                if intent.overlap { try await Task.sleep(for: .milliseconds(160)) }
                guard !Task.isCancelled, .now < intent.deadline,
                      self?.board.changeCount == intent.count else { return }
                let text = try await read()
                guard let self, !Task.isCancelled, allowDownload,
                      pendingCopy?.id == intent.id, .now < intent.deadline else { return }
                self.pendingCopy = nil
                expiry?.cancel()
                apply(text, replacing: intent.count)
            } catch {
                if !Task.isCancelled, self?.pendingCopy?.id == intent.id, .now < intent.deadline {
                    self?.cancelCopy()
                    self?.onError?("Could not copy remote text.")
                }
            }
        }
    }

    private func apply(_ text: String, replacing count: Int) {
        guard !text.isEmpty, text.utf8.count <= Self.limit, board.changeCount == count else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(text, forType: .string) else {
            onError?("Could not write the local clipboard.")
            return
        }
        remoteChange = board.changeCount
    }
}

// Each receiver owns its delegate. A queued reply from a closed receiver
// cannot complete a subsequent copy in another window.
@MainActor final class ClipboardChannel: NSObject, RTCDataChannelDelegate {
    weak var sync: ClipboardSync?
    var onEnd: ((String) -> Void)?
    var onCursor: (() -> Void)?
    var onUpdate: (() -> Void)?
    private var nextUpdate = ContinuousClock.now
    var cursor = "default" {
        didSet { if oldValue != cursor { onCursor?() } }
    }
    func receive(_ data: Data, binary: Bool) {
        if !binary {
            switch String(data: data, encoding: .utf8) {
            case "session-replaced": onEnd?("Another viewer took control.")
            case "direction-switched": onEnd?("The direction of control changed.")
            case "session-locked": onEnd?("The remote computer locked the session.")
            default: break
            }
        } else if data.first == 0x16 {
            // Use the event only as a hint. Fetch the authoritative, bounded status.
            if data.count >= 9, .now >= nextUpdate {
                nextUpdate = .now + .seconds(2)
                onUpdate?()
            }
        } else if data.first == 0x11, data.count > 2, Int(data[data.startIndex + 1]) == data.count - 2 {
            cursor = String(data: data.dropFirst(2), encoding: .utf8) ?? "default"
        } else { sync?.receive(data) }
    }
    init(_ sync: ClipboardSync?) { self.sync = sync }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data, binary = buffer.isBinary
        guard !data.isEmpty, binary ? data.count <= 1_048_576 : data.count <= 64 else { return }
        Task { @MainActor [weak self] in self?.receive(data, binary: binary) }
    }
}
