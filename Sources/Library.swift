import TailRoveCore
import SwiftUI

// Record only saved IDs. Quick Connect destinations never enter recent history.
struct LibraryOrder: Codable, Equatable {
    var favorites = Set<Int>()
    var recent = [Int]()
    static let key = "viewer.library.order"
    static func decode(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    mutating func visit(_ id: Int) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        recent = Array(recent.prefix(5))
    }

    mutating func remove(_ id: Int) {
        favorites.remove(id)
        recent.removeAll { $0 == id }
    }

    func sorted(_ computers: [Computer]) -> [Computer] {
        func rank(_ id: Int) -> Int {
            favorites.contains(id) ? -1 : recent.firstIndex(of: id) ?? 10
        }
        return computers.sorted { a, b in
            let left = rank(a.id), right = rank(b.id)
            return left == right ? a.name.localizedStandardCompare(b.name) == .orderedAscending : left < right
        }
    }
}

enum ComputerLibrary {
    private static let highWater = "viewer.library.highWater"

    @MainActor static func reserveID(_ list: [Computer], store: UserDefaults = .standard) throws -> Int {
        let last = max(store.integer(forKey: highWater), list.map(\.id).max() ?? 0)
        guard last < 9_007_199_254_740_991 else { throw ViewerError("No computer IDs available.") }
        store.set(last + 1, forKey: highWater)
        return last + 1
    }

    static func validate(_ original: Computer, in list: [Computer]) throws {
        guard list.contains(original) else {
            throw ViewerError("Another window changed or removed this computer. Copy your edits, then reopen it.")
        }
    }

    static func lastAlias(_ original: Computer, in list: [Computer]) -> Bool {
        guard let id = original.pairingDestination else { return false }
        return !list.contains { $0.id != original.id && $0.pairingDestination == id }
    }

    @MainActor static func removing(_ original: Computer, from list: [Computer], clear: Bool,
                                    store: UserDefaults = .standard) throws -> [Computer] {
        try validate(original, in: list)
        // Preserve the high-water mark even when deleting the last legacy record.
        store.set(max(original.id, store.integer(forKey: highWater)), forKey: highWater)
        if clear, lastAlias(original, in: list), let id = original.pairingDestination {
            for key in [ViewerOptions.key(id), WakeTarget.key(id), AudioPreference.key(id), MonitorOptions.key(id), MonitorOptions.key(id) + ".recovery"] {
                store.removeObject(forKey: key)
            }
        }
        return list.filter { $0.id != original.id }
    }
}

@MainActor final class ViewerSessions {
    static let shared = ViewerSessions()
    private var pending = [UUID: Computer]()
    func prepare(_ computer: Computer) -> UUID {
        let token = UUID()
        pending[token] = computer
        return token
    }
    func take(_ token: UUID) -> Computer? { pending.removeValue(forKey: token) }
    private let sessions = NSHashTable<Session>.weakObjects()
    func add(_ session: Session) { sessions.add(session) }
    private var closing = [UUID: (owner: ObjectIdentifier, addresses: Set<String>, cleanup: Task<Void, Never>)]()
    /// The returned task finishes after the reservation is removed, not just after transport cleanup.
    @discardableResult
    func hold(_ addresses: Set<String>, owner: Session, until cleanup: Task<Void, Never>) -> Task<Void, Never> {
        let token = UUID()
        closing[token] = (ObjectIdentifier(owner), addresses, cleanup)
        return Task { [weak self] in
            await cleanup.value
            self?.closing.removeValue(forKey: token)
        }
    }
    func busy(_ id: String, except owner: Session) -> Bool {
        if closing.values.contains(where: { $0.owner != ObjectIdentifier(owner) && $0.addresses.contains(id) }) {
            return true
        }
        return sessions.allObjects.contains {
            guard $0 !== owner, $0.target?.id == id || $0.reservations.contains(id) else { return false }
            switch $0.phase {
            case .idle, .failed: return false
            default: return true
            }
        }
    }
    var inUse: Bool {
        !closing.isEmpty || !pending.isEmpty || sessions.allObjects.contains {
            switch $0.phase {
            case .idle, .failed: false
            default: true
            }
        }
    }
    func stop() -> [Task<Void, Never>] {
        // A viewer may have closed and deallocated just before Quit. Its
        // temporary display still needs the authenticated cleanup request.
        let pending = closing.values.map(\.cleanup)
        return pending + sessions.allObjects.compactMap { session in
            session.disconnect()
            return session.cleanup
        }
    }
}
