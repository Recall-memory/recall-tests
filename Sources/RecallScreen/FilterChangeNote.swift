import Foundation

struct WindowListing: Equatable, Sendable {
    var owners: [UInt32: Int32] = [:]
    var onScreen: Set<UInt32> = []

    static func == (_: WindowListing, _: WindowListing) -> Bool { true }
}

enum FilterChangeNote {
    static func reasons(from old: CaptureFilterPlan, to new: CaptureFilterPlan) -> [String] {
        var counts: [String: Int] = [:]
        for window in new.exceptedWindowIDs.subtracting(old.exceptedWindowIDs) {
            let owner = new.listing.owners[window] ?? ScreenWindow.noOwner
            let kind = new.browserProcessIDs.contains(owner) ? "browser" : "other"
            let app = old.streamProcessIDs.contains(owner) ? "running" : "new"
            let sight = new.listing.onScreen.contains(window) ? "visible" : "invisible"
            let age = old.listing.owners[window] == nil ? "new" : "known"
            counts["left out: \(age) \(sight) window of a \(app) \(kind) app", default: 0] += 1
        }
        for window in old.exceptedWindowIDs.subtracting(new.exceptedWindowIDs) {
            let isClosed = new.listing.owners[window] == nil
            counts[isClosed ? "left-out window closed" : "window allowed again", default: 0] += 1
        }
        let added = new.streamProcessIDs.subtracting(old.streamProcessIDs).count
        if added > 0 { counts["app added", default: 0] += added }
        let gone = old.streamProcessIDs.subtracting(new.streamProcessIDs).count
        if gone > 0 { counts["app gone", default: 0] += gone }
        if new.ownWindows != old.ownWindows { counts["own window", default: 0] += 1 }
        if new.makesLocalOnly(beyond: old) { counts["window now only for this Mac", default: 0] += 1 }
        return counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
    }

    static func name(_ change: CaptureFilterPlan.StreamChange) -> String {
        switch change {
        case .none: "none"
        case .widens: "SHOWS MORE"
        case .tightens: "HIDES"
        case .refreshesEvidence: "REFRESH"
        }
    }

    static func note(from old: CaptureFilterPlan?, to new: CaptureFilterPlan) {
        guard let old else { return }
        let change = new.streamChange(from: old)
        guard change != .none else { return }
        let reasons = reasons(from: old, to: new).joined(separator: " + ")
        LossDiary.shared.note(.change, "\(name(change)): \(reasons)")
    }
}
