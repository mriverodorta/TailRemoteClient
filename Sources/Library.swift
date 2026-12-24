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
    func busy(_ id: String, except owner: Session) -> Bool {
        sessions.allObjects.contains {
            guard $0 !== owner, $0.target?.id == id else { return false }
            switch $0.phase {
            case .idle, .failed: return false
            default: return true
            }
        }
    }
    func stop() -> [Task<Void, Never>] {
        sessions.allObjects.compactMap { session in
            session.disconnect()
            return session.cleanup
        }
    }
}
