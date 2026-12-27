import Foundation
import RecallCore
import os

package final class CallHideRules: Sendable {
    package static let shared = CallHideRules()
    static let freshFor: Duration = .seconds(5)

    private struct Known {
        var directory: URL
        var filter: ShareFilter
        var read: ContinuousClock.Instant
        var isHeld = false
    }

    private let known = OSAllocatedUnfairLock(initialState: Known?.none)

    package init() {}

    package func settingsAreThere() {
        known.withLock { $0?.isHeld = false }
    }

    package func filter(in directory: URL, now: ContinuousClock.Instant = .now) throws
        -> ShareFilter
    {
        do {
            let filter =
                try ConfigFile.savedFilter(in: directory)
                ?? RecallConfig(dataDirectory: directory).claudeHidden
            known.withLock { $0 = Known(directory: directory, filter: filter, read: now) }
            return filter
        } catch let error as ConfigFileError where error.isLost {
            return try known.withLock { known in
                guard let last = known, last.directory == directory,
                    last.isHeld || now - last.read <= Self.freshFor
                else { throw error }
                known?.isHeld = true
                return last.filter
            }
        }
    }
}
