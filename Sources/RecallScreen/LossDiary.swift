import Foundation

final class LossDiary: @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Kind: String, CaseIterable, Sendable {
        case saved
        case unneeded = "not saved"
        case dropped
        case refused = "not asked for"
        case failed = "steady timer"
        case change = "filter change"

        var isLoss: Bool { self != .saved && self != .change }
    }

    struct Entry: Equatable, Sendable {
        var kind: Kind
        var reason: String
        var at: Instant
    }

    static let shared = LossDiary()

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var isOpen = false

    func open() {
        lock.withLock {
            entries = []
            isOpen = true
        }
    }

    func note(_ kind: Kind, _ reason: String, at time: Instant = .now) {
        lock.withLock {
            guard isOpen else { return }
            entries.append(Entry(kind: kind, reason: reason, at: time))
        }
    }

    var all: [Entry] { lock.withLock { entries } }
}
