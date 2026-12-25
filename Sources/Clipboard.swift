import AppKit
import WebRTC

// One instance per connection. Only an explicit remote copy authorizes an
// incoming clipboard update. Never poll the viewing Mac's pasteboard.
@MainActor final class ClipboardSync {
    static let limit = 2 * 1024 * 1024
    private let board: NSPasteboard
    private let read: () async throws -> String
    private let write: (String) async throws -> Void
    private var remoteChange: Int?
    private struct CopyIntent {
        let count: Int
        let deadline: ContinuousClock.Instant
        let overlap: Bool
        let id = UUID()
    }
    private var pendingCopy: CopyIntent?
    private var fetch: Task<Void, Never>?
    var allowUpload = true
    var allowDownload = true { didSet { if !allowDownload { cancelCopy() } } }
    var onError: ((String) -> Void)?

    init(board: NSPasteboard = .general, read: @escaping () async throws -> String,
         write: @escaping (String) async throws -> Void) {
        self.board = board
        self.read = read
        self.write = write
    }

    func expectCopy(timeout: Duration = .seconds(3)) {
        let overlap = pendingCopy.map { .now < $0.deadline } ?? false
        cancelCopy()
        let count = board.changeCount
        // A fast remote copy/paste must use the original host clipboard, even
        // before the host's next notification or for a non-text selection.
        remoteChange = count
        guard allowDownload else { return }
        pendingCopy = CopyIntent(count: count, deadline: .now + timeout, overlap: overlap)
    }

    #if VIEWER_TESTS
    func waitForPendingRead() async { await fetch?.value }
    #endif

    func cancelCopy() {
        pendingCopy = nil
        fetch?.cancel()
        fetch = nil
    }

    var localChange: Int? {
        guard allowUpload else { return nil }
        let count = board.changeCount
        return count == remoteChange ? nil : count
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
        try await write(text)
        try Task.checkCancellation()
        remoteChange = change
    }

    func receive(_ data: Data) {
        guard allowDownload, let pendingCopy, ContinuousClock.now < pendingCopy.deadline,
              board.changeCount == pendingCopy.count else { return }
        if data.first == 0x13 { cancelCopy(); return } // File references stay on the remote Mac.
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
                pendingCopy = nil
                apply(text, replacing: intent.count)
            } catch {
                if !Task.isCancelled, self?.pendingCopy?.id == intent.id, .now < intent.deadline {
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
    init(_ sync: ClipboardSync?) { self.sync = sync }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.isBinary, let type = buffer.data.first, [0x12, 0x13, 0x15].contains(type) else { return }
        let data = buffer.data
        Task { @MainActor [weak self] in self?.sync?.receive(data) }
    }
}
