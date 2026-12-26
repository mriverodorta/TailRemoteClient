import Foundation
import TailRoveCore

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
}
