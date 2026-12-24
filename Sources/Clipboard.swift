import AppKit
import WebRTC

// One instance per connection. Only an explicit remote copy authorizes an
// incoming clipboard update. Never poll the viewing Mac's pasteboard.
@MainActor final class ClipboardSync: NSObject, RTCDataChannelDelegate {
    static let limit = 2 * 1024 * 1024
    private let board: NSPasteboard
    private let read: () async throws -> String
    private let write: (String) async throws -> Void
    private var remoteChange: Int?
    private var pendingCopy: (count: Int, deadline: ContinuousClock.Instant)?
    private var fetch: Task<Void, Never>?
    var allowUpload = true
    var allowDownload = true
    var onError: ((String) -> Void)?

    init(board: NSPasteboard = .general, read: @escaping () async throws -> String,
         write: @escaping (String) async throws -> Void) {
        self.board = board
        self.read = read
        self.write = write
    }

    func expectCopy() {
        cancelCopy()
        let count = board.changeCount
        // A fast remote copy/paste must use the original host clipboard, even
        // before the host's next notification or for a non-text selection.
        remoteChange = count
        guard allowDownload else { return }
        pendingCopy = (count, .now + .seconds(3))
    }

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

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.isBinary, let type = buffer.data.first, [0x12, 0x13, 0x15].contains(type) else { return }
        let data = buffer.data
        Task { @MainActor [weak self] in self?.receive(data) }
    }

    func receive(_ data: Data) {
        guard allowDownload, let pendingCopy, ContinuousClock.now < pendingCopy.deadline,
              board.changeCount == pendingCopy.count else { return }
        if data.first == 0x13 { cancelCopy(); return } // File references stay on the remote Mac.
        if data.first == 0x15 || data == Data([0x12, 1, 0, 0, 0, 0]) {
            // Rich selections can also have a plain text representation.
            cancelCopy()
            fetch = Task { [weak self, read] in
                do {
                    let text = try await read()
                    guard !Task.isCancelled else { return }
                    self?.apply(text, replacing: pendingCopy.count)
                } catch {
                    if !Task.isCancelled { self?.onError?("Could not copy remote text.") }
                }
            }
            return
        }
        guard data.count >= 6, data.first == 0x12, data[data.startIndex + 1] == 0 else { return }
        let size = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self)) }
        guard size <= 65536, data.count == 6 + Int(size),
              let text = String(data: data.dropFirst(6), encoding: .utf8) else { return }
        cancelCopy()
        apply(text, replacing: pendingCopy.count)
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
