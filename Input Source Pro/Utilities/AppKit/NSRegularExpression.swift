import Foundation

extension NSRegularExpression {
    static let maximumMatchInputBytes = 64 * 1024
    enum BoundedMatchResult: Equatable {
        case matched
        case notMatched
        case timedOut
        case failed
    }

    /// Foundation reports progress during long matches. This is a best-effort
    /// deadline between callbacks, not a hard real-time or compilation limit.
    func boundedMatch(
        _ string: String,
        deadline: TimeInterval = .infinity,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> BoundedMatchResult {
        guard string.utf8.prefix(Self.maximumMatchInputBytes + 1).count <= Self.maximumMatchInputBytes else {
            return .failed
        }
        let deadline = min(deadline, now() + 0.025)
        guard now() < deadline else { return .timedOut }
        let range = NSRange(location: 0, length: string.utf16.count)
        var outcome = BoundedMatchResult.notMatched
        enumerateMatches(in: string, options: .reportProgress, range: range) { result, flags, stop in
            if flags.contains(.internalError) {
                outcome = .failed
                stop.pointee = true
            } else if now() >= deadline {
                outcome = .timedOut
                stop.pointee = true
            } else if result != nil {
                outcome = .matched
                stop.pointee = true
            }
        }
        return outcome
    }
}
