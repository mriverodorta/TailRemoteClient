import Foundation

struct PictureRecovery {
    var acknowledged = false
    private var lastRequest: ContinuousClock.Instant?
    mutating func request(at now: ContinuousClock.Instant) -> Bool {
        guard lastRequest.map({ now - $0 >= .seconds(2) }) ?? true else { return false }
        lastRequest = now
        return true
    }
}
