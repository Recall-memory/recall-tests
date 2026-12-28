public enum ShareRefusal: String, CaseIterable, Comparable, Sendable {
    case excludedApp = "excluded app or something it started"
    case privateWindow = "private or excluded window open"
    case recallWindow = "Recall window open"
    case systemPanel = "notification or widget showing"
    case unknownApp = "unknown app or late picture"
    case unreadable = "apps or windows unreadable"
    case lateAnswer = "late answer"
    case lostTrack = "busy, asleep or just started"
    case noProof = "not enough readings"
    case badList = "app list too long or damaged"
    case everyWindow = "every window recorded"

    public static func < (lhs: ShareRefusal, rhs: ShareRefusal) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }
}

public struct ShareTally: Equatable, Sendable {
    public var passed = 0
    public var refusals: [ShareRefusal: Int] = [:]

    public init() {}

    public var refused: Int { refusals.values.reduce(0, +) }

    mutating func count(_ refusal: ShareRefusal?) {
        if let refusal {
            refusals[refusal, default: 0] += 1
        } else {
            passed += 1
        }
    }

    var total: String? {
        guard passed + refused > 0 else { return nil }
        return "app check: \(passed) pictures passed, \(refused) refused"
    }

    public var line: String? {
        guard let total else { return nil }
        let reasons = refusals.keys.sorted().compactMap { reason in
            refusals[reason].map { "\($0) \(reason.rawValue)" }
        }
        let details = reasons.isEmpty ? "" : " (" + reasons.joined(separator: ", ") + ")"
        return total + details
    }
}
