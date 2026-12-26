import Foundation
import os

package final class SavedPages: Sendable {
    private struct Gap {
        var start: Date
        var end: Date?
    }

    private struct State {
        var lookedUntil: Date?
        var heldSince: Date?
        var stoppedAt: Date?
        var gaps: [Gap] = []

        mutating func open(at start: Date) {
            if let index = gaps.firstIndex(where: { $0.end == nil }) {
                gaps[index].start = min(start, gaps[index].start)
            } else {
                add(Gap(start: start))
            }
        }

        private mutating func add(_ gap: Gap) {
            gaps.append(gap)
            guard gaps.count > SavedPages.mostGaps,
                let oldest = gaps.firstIndex(where: { $0.end != nil })
            else { return }
            gaps.remove(at: oldest)
        }

        mutating func forgetHeld(at date: Date) {
            if let heldSince { add(Gap(start: heldSince, end: max(date, heldSince))) }
            heldSince = nil
        }

        mutating func close(at date: Date) {
            for index in gaps.indices where gaps[index].end == nil {
                gaps[index].end = max(date, gaps[index].start)
            }
        }
    }

    private static let mostGaps = 100

    private let state = OSAllocatedUnfairLock(initialState: State())

    package func startedLooking(at date: Date) {
        state.withLock { $0.lookedUntil = $0.lookedUntil ?? date }
    }

    package func looked(at date: Date, onSavedPage: Bool) {
        state.withLock {
            $0.forgetHeld(at: date)
            if onSavedPage { $0.close(at: date) }
            $0.lookedUntil = date
        }
    }

    package func stoppedLooking(at date: Date) {
        state.withLock {
            $0.forgetHeld(at: date)
            $0.lookedUntil = nil
            $0.stoppedAt = date
        }
    }

    package func held(since date: Date?) {
        state.withLock { $0.heldSince = date ?? $0.heldSince }
    }

    package func savedHeld() {
        state.withLock { $0.heldSince = nil }
    }

    package func forgotHeld(at date: Date) {
        state.withLock { $0.forgetHeld(at: date) }
    }

    package func lost() {
        state.withLock {
            let start = [$0.heldSince, $0.lookedUntil].compactMap { $0 }.min()
            $0.heldSince = nil
            $0.open(at: start ?? $0.stoppedAt ?? .distantPast)
        }
    }

    package func dropped(at date: Date) {
        state.withLock {
            let start = [$0.heldSince, $0.lookedUntil].compactMap { $0 }.min()
            $0.heldSince = start ?? $0.stoppedAt ?? .distantPast
            $0.forgetHeld(at: date)
        }
    }

    package func end(for start: Date) -> Date? {
        state.withLock {
            let gaps = $0.gaps.filter { $0.end.map { $0 >= start } ?? true }.map(\.start)
            return ([$0.lookedUntil, $0.heldSince].compactMap { $0 } + gaps).min()
        }
    }
}

extension MomentStore {
    package var savedPages: SavedPages { database.savedPages }
}
