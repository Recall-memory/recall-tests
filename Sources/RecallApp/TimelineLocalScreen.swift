import Foundation
import RecallCore
import RecallKit
import RecallStorage

enum TimelineLocalScreen {
    static let throttle: TimeInterval = 0.5

    static func hidden(in context: CaptureContext) throws -> ShareFilter {
        let folder = context.dataDirectory
        return try ConfigFile.savedFilter(in: folder)
            ?? RecallConfig(dataDirectory: folder).claudeHidden
    }

    @MainActor
    static func notesAccess(to context: CaptureContext, reopening: Bool)
        -> (@MainActor () -> Bool)?
    {
        var original: ShareFilter?
        var wasLost = false
        do {
            original = try hidden(in: context)
        } catch {
            guard reopening, (error as? ConfigFileError)?.isLost == true else { return nil }
            wasLost = true
        }
        return {
            do {
                let current = try hidden(in: context)
                wasLost = false
                if original == nil { original = current }
                return current == original
            } catch {
                if (error as? ConfigFileError)?.isLost == true { wasLost = true }
                return wasLost
            }
        }
    }

    static func spans(of evidence: TimelineEvidence, window: RecentReplayWindow?)
        -> [(start: Date, end: Date)]
    {
        if let window {
            return window.duration > 0 ? [(start: window.start, end: window.end)] : []
        }
        return evidence.selection.stretches.map {
            (start: $0.start, end: max($0.end, $0.start.addingTimeInterval(LocalPlayLookup.tick)))
        }
    }

    static func shows(in window: RecentReplayWindow, context: CaptureContext) async -> Bool {
        guard window.duration > 0 else { return false }
        return await Task.detached(priority: .utility) {
            let reader = CoverageReader(
                database: context.database,
                files: context.mediaFiles
            )
            let frames = try? reader.localOnlyFrames(
                from: window.start.addingTimeInterval(-LocalPlayLookup.hold),
                to: window.end
            )
            if frames?.isEmpty == false { return true }
            let lookup = LocalPlayLookup(context: context, hidden: ShareFilter())
            let displays = try? lookup.evidenced(from: window.start, to: window.end, near: [])
            return (displays ?? []).contains {
                guard case .local? = try? lookup.view(at: window.start, displayID: $0) else {
                    return false
                }
                return true
            }
        }.value
    }

    static func displays(of evidence: TimelineEvidence) -> Set<UInt32> {
        Set(evidence.frames.flatMap { $0.map(\.record.displayID) })
    }

    static func preferred(in evidence: TimelineEvidence?, at place: TimelinePlace?) -> UInt32? {
        guard let evidence, let place, evidence.frames.indices.contains(place.stretch) else {
            return nil
        }
        let shown = Set(evidence.frames[place.stretch].map(\.record.displayID))
        return shown.count == 1 ? shown.first : nil
    }
}

extension TimelineSelection {
    init?(silent window: RecentReplayWindow) {
        guard window.duration > 0 else { return nil }
        let stretch = TimelineStretch(
            start: window.start,
            end: window.end,
            periods: [],
            bounded: true
        )
        stretches = [stretch]
        starts = [0]
        length = stretch.length
    }
}
