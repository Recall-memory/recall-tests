import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import os

package struct ClaudeSharing: Sendable {
    private let lastFilter = OSAllocatedUnfairLock(initialState: Optional<ShareFilter>.none)

    package init() {}

    func current(in directory: URL, keeping: @Sendable () -> Bool) throws -> ShareFilter? {
        try lastFilter.withLock { previous in
            var current = try ConfigFile.claudeFilter(in: directory)
            var isInPlace = keeping()
            if isInPlace, current == nil {
                current = try ConfigFile.savedFilter(in: directory)
                isInPlace = keeping()
            }
            guard isInPlace else {
                var passing = current ?? previous
                passing?.windowCopies = nil
                return passing
            }
            if let current {
                previous = current
            } else {
                previous?.windowCopies = nil
            }
            return previous
        }
    }
}

public struct RecallQueries: Sendable {
    var database: RecallDatabase
    var searcher: any SearchProviding
    let recordingControl: RecordingControl
    let dataDirectory: URL
    let mediaFiles: LazyMediaFiles?
    var followsSharing = false
    private var sharing = ClaudeSharing()
    private let knownExclusions: KnownExclusions
    let frameCache = DecryptedSegmentCache()

    public init(
        database: RecallDatabase,
        searcher: any SearchProviding,
        control: RecordingControl,
        dataDirectory: URL,
        mediaFiles: LazyMediaFiles? = nil,
        exclusions: LiveExclusions? = nil
    ) {
        knownExclusions = KnownExclusions(exclusions)
        self.database = database
        self.searcher = searcher
        self.recordingControl = control
        self.dataDirectory = dataDirectory
        self.mediaFiles = mediaFiles
    }

    static let defaultSpan: TimeInterval = 3_600

    package func refreshingClaudeFilter(using session: ClaudeSharing? = nil) throws -> RecallQueries
    {
        do {
            var current = self
            current.followsSharing = true
            current.sharing = session ?? sharing
            let filter = try current.sharing.current(in: dataDirectory) {
                database.isInPlace
            }
            if let filter { return current.hiding(filter) }
            var launched = database.sharingRules
            guard launched.windowCopies != nil else { return current }
            launched.windowCopies = nil
            return current.hiding(launched)
        } catch let error as ConfigFileError where error.isLost {
            throw APIError(
                status: 500,
                code: "config",
                message: "Recall's settings file is missing, so nothing is shared. "
                    + "Only the person who uses that Mac can fix this. Don't create or change "
                    + "the file. Ask them to look in the Recall menu there, or to open Recall "
                    + "if it's closed."
            )
        } catch {
            throw APIError(
                status: 500,
                code: "config",
                message: "Cannot read the sharing settings."
            )
        }
    }

    package func pictureSharing(forImageTool: Bool = false) throws -> PictureSharing {
        var exclusions = followsSharing ? try currentExclusions() : nil
        let shownCopies = exclusions.flatMap(shownWindowCopies(under:))
        if forImageTool { exclusions?.recordsPrivateWindows = false }
        return PictureSharing(
            database: database,
            files: forImageTool ? nil : mediaFiles,
            exclusions: exclusions,
            shownCopies: shownCopies,
            provesApp: !forImageTool
        )
    }

    private func shownWindowCopies(under exclusions: ExclusionList) -> WindowCopyRange? {
        guard database.isInPlace,
            var config = try? ConfigFile.load(dataDirectory: dataDirectory)
        else { return nil }
        config.exclusions = exclusions
        config.claudeHidden = database.sharingRules
        return WindowCopyRules.shown(config, in: dataDirectory)
    }

    func stillShares(_ frame: FrameRecord) throws -> Bool {
        let current = followsSharing ? try refreshingClaudeFilter() : self
        return try current.pictureSharing().mayLeave(frame)
    }

    func currentExclusions() throws -> ExclusionList {
        do {
            return try knownExclusions.current(in: dataDirectory) { database.isInPlace }
        } catch {
            throw APIError(
                status: 500,
                code: "config",
                message: "Cannot read the list of apps and sites to leave out."
            )
        }
    }

    package func contextToCopy(using session: ClaudeSharing) throws -> String {
        guard database.isInPlace else { throw HistoryMoved() }
        let note = try refreshingClaudeFilter(using: session).currentContext(QueryParameters([:]))
        guard database.isInPlace else { throw HistoryMoved() }
        return note
    }

    func hiding(_ filter: ShareFilter) -> RecallQueries {
        var shared = self
        shared.database = database.hiding(filter)
        shared.searcher = searcher.reading(shared.database)
        return shared
    }

    public func search(
        _ parameters: QueryParameters,
        answerLines: Bool = false
    ) async throws -> SearchReply {
        try await search(parameters, answerLines: answerLines, phrase: false, excerptLength: nil)
    }

    func search(
        _ parameters: QueryParameters,
        answerLines: Bool,
        phrase: Bool,
        groupsRepeatedSpeech: Bool = false,
        excerptLength: Int?
    ) async throws -> SearchReply {
        try parameters.requireOnly(
            ["q", "mode", "kind", "app", "speaker", "since", "until", "limit", "cwd"]
        )
        guard let query = try parameters.string("q", maxLength: 500) else {
            throw APIError.badRequest("q is required: the words to look for.")
        }
        let selected: SearchMode? = try parameters.choice("mode")
        if phrase && (!(searcher is ServiceSearch) || (selected != nil && selected != .keyword)) {
            throw APIError.badRequest("Phrase search requires keyword search.")
        }
        let mode = selected ?? (phrase ? .keyword : searcher.supportedModes[0])
        guard searcher.supportedModes.contains(mode) else {
            let modes = searcher.supportedModes.map(\.rawValue).joined(separator: ", ")
            throw APIError.badRequest("mode=\(mode.rawValue) is not available now. Use \(modes).")
        }
        let since = try parameters.time("since")
        let until = try parameters.time("until")
        if let since, let until, since >= until {
            throw APIError.badRequest("since must be before until.")
        }
        var request = SearchRequest(
            query: query,
            mode: mode,
            kind: try parameters.choice("kind") ?? .all,
            app: try parameters.string("app"),
            speaker: try parameters.string("speaker"),
            since: since,
            until: until,
            limit: try parameters.limit(default: 20, max: 100),
            titleOrURLContains: try parameters.projectNames("cwd")
        )
        request.phrase = phrase
        request.answerLines = answerLines && !phrase
        request.groupsRepeatedSpeech = groupsRepeatedSpeech
        request.excerptLength = excerptLength
        request.newerFirst = NewerFirst.forApps
        request.askedAt = parameters.now
        guard followsSharing else { return try await searcher.search(request) }
        var current = self
        for _ in 1...SearchService.maximumReads {
            let reply = try await current.searcher.search(request)
            guard let fresh = try current.withRulesNow() else { return reply }
            current = fresh
        }
        throw Self.rulesKeepChanging
    }

    public func timeline(_ parameters: QueryParameters) throws -> TimelinePage {
        try underCurrentRules { try $0.builtTimeline(parameters) }
    }

    private func builtTimeline(_ parameters: QueryParameters) throws -> TimelinePage {
        try parameters.requireOnly(["since", "until", "limit"])
        let range = try parameters.timeRange(defaultSpan: Self.defaultSpan)
        let limit = try parameters.limit(default: 30, max: 1_000)
        var fetch = limit + 1
        while true {
            let moments = try database.moments.moments(
                from: range.since,
                to: range.until,
                limit: fetch,
                newestFirst: true
            )
            let transcripts = try database.transcripts.segments(
                from: range.since,
                to: range.until,
                limit: fetch,
                newestFirst: true,
                withTextOnly: true
            )
            let speech = transcripts.map(RecordEntry.init(transcript:))
            func makePage(_ screens: [RecordEntry]) -> TimelinePage {
                let newestFirst = (screens + speech).sorted { $0.startedAt > $1.startedAt }
                return TimelinePage(newestFirst: newestFirst, limit: limit, since: range.since)
            }

            var screens: [RecordEntry] = []
            var textBytes = 0
            for moment in moments {
                let entry = RecordEntry(moment: moment)
                screens.append(entry)
                textBytes += entry.text.utf8.count
                if textBytes > RecordEntry.pageByteBudget { break }
            }
            var page = makePage(screens)
            var shown = page.entries.filter { $0.kind == .screen }.count
            if shown == screens.count, screens.count < moments.count {
                screens += moments.dropFirst(screens.count).map { RecordEntry(moment: $0) }
                page = makePage(screens)
                shown = page.entries.filter { $0.kind == .screen }.count
            }
            if shown < fetch, page.entries.count - shown < fetch {
                return page
            }
            fetch *= 2
        }
    }

    public func transcript(_ parameters: QueryParameters) throws -> RecordPage {
        try transcript(parameters, micOnly: false)
    }

    func transcript(_ parameters: QueryParameters, micOnly: Bool) throws -> RecordPage {
        try underCurrentRules { try $0.builtTranscript(parameters, micOnly: micOnly) }
    }

    private func builtTranscript(
        _ parameters: QueryParameters,
        micOnly: Bool
    ) throws -> RecordPage {
        let fields = ["since", "until", "speaker", "limit"]
        try parameters.requireOnly(micOnly ? fields : fields + ["conversations", "call"])
        let call = try callRange(parameters)
        var bounds = parameters
        if micOnly, parameters.values["until"] == nil {
            bounds.values["until"] = Self.micTime(parameters.now)
            bounds.now = try bounds.time("until") ?? parameters.now
        }
        let range =
            if micOnly {
                try bounds.timeRange(defaultSpan: 120)
            } else {
                try call ?? speechRange(parameters)
            }
        let speaker = try parameters.string("speaker")
        let limit = try parameters.limit(default: 500, max: 2_000)
        var fetch = limit + 1
        while true {
            let segments = try database.transcripts.segments(
                startedFrom: range.since,
                to: range.until,
                speaker: speaker,
                limit: fetch,
                withTextOnly: true,
                micOnly: micOnly
            )
            var entries = segments.map(RecordEntry.init(transcript:))
            let count = RecordEntry.pageCount(of: entries, limit: limit)
            if count == fetch {
                fetch *= 2
                continue
            }
            if !micOnly {
                let labeled = try withWindows(Array(entries.prefix(count)), until: range.until)
                entries.replaceSubrange(0..<count, with: labeled)
            }
            var page = RecordPage(
                sorted: entries,
                limit: limit,
                budgetNote: Self.transcriptPageNote
            )
            if micOnly, let anchor = bounds.values["until"], parameters.values["until"] == nil {
                let start = Self.micTime(range.since)
                let action =
                    if page.hasMore {
                        "Next page uses since=nextSince, "
                    } else if parameters.values["since"] == nil {
                        "To recheck this remark later omit since and use "
                    } else if QueryParameters.date(from: start) == range.since {
                        "To recheck later use since=\(start), "
                    } else {
                        "To recheck later keep the original absolute start and use "
                    }
                page.note = action + "until=\(anchor), micOnly=true and the same speaker filter."
            } else if micOnly, page.hasMore {
                page.note =
                    "Next page uses since=nextSince and the same until, speaker and micOnly=true."
            } else if call != nil, page.hasMore {
                page.note = Self.callPageNote(until: range.until)
            }
            if micOnly, page.entries.isEmpty {
                let gap =
                    "No matching mic transcript. Audio may still be processing. Recording status is unknown."
                page.note = [gap, page.note].compactMap { $0 }.joined(separator: " ")
            }
            return page
        }
    }

    private static func micTime(_ time: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: time)
    }

    static let transcriptWindowLimit = 256

    private func withWindows(_ entries: [RecordEntry], until: Date) throws -> [RecordEntry] {
        var intervals: [DateInterval] = []
        for entry in entries {
            let end = min(entry.endedAt ?? entry.startedAt, until)
            guard entry.startedAt < end else { continue }
            if let last = intervals.last, entry.startedAt <= last.end {
                intervals[intervals.count - 1].end = max(last.end, end)
            } else {
                intervals.append(DateInterval(start: entry.startedAt, end: end))
            }
        }
        let moments = try database.moments.windowObservations(
            during: intervals,
            limit: Self.transcriptWindowLimit + 1
        )
        guard moments.count <= Self.transcriptWindowLimit else { return entries }
        var remaining = moments[...]
        struct WindowLabel: Equatable {
            let app: String
            let title: String
        }
        var previous: WindowLabel?
        return entries.map { entry in
            while let first = remaining.first,
                (first.updatedAt ?? first.timestamp) < entry.startedAt
            {
                remaining.removeFirst()
            }
            let end = min(entry.endedAt ?? entry.startedAt, until)
            guard end > entry.startedAt else {
                previous = nil
                return entry
            }
            var label: WindowLabel?
            for moment in remaining {
                if moment.timestamp >= end { break }
                guard (moment.updatedAt ?? moment.timestamp) >= entry.startedAt else { continue }
                let candidate = WindowLabel(app: moment.appName, title: moment.windowTitle)
                if let label, label != candidate {
                    previous = nil
                    return entry
                }
                label = candidate
            }
            defer { previous = label }
            guard let label, !label.app.isEmpty || !label.title.isEmpty else { return entry }
            var labeled = entry
            if label == previous {
                labeled.sameWindow = true
            } else {
                labeled.app = label.app.isEmpty ? nil : label.app
                labeled.windowTitle = label.title.isEmpty ? nil : label.title
            }
            return labeled
        }
    }

    private func speechRange(_ parameters: QueryParameters) throws -> (since: Date, until: Date) {
        guard let count = try parameters.wholeNumber("conversations") else {
            return try parameters.timeRange(defaultSpan: Self.defaultSpan)
        }
        guard try parameters.string("since") == nil else {
            throw APIError.badRequest("Use since or conversations, not both.")
        }
        let until = try parameters.time("until") ?? parameters.now
        let since = try database.transcripts.speechGroupStart(count, before: until) ?? until
        return (since, until)
    }

    static let transcriptPageNote =
        "Page ended near 6 KB, before limit. Next: since=nextSince, same until and speaker."

    public func digest(_ parameters: QueryParameters) throws -> DigestResponse {
        try underCurrentRules { try $0.builtDigest(parameters) }
    }

    private func builtDigest(_ parameters: QueryParameters) throws -> DigestResponse {
        try parameters.requireOnly(["date"])
        guard let asked = try parameters.string("date") else {
            throw APIError.badRequest("date is required, like 2026-11-28.")
        }
        let date = Self.day(named: asked, now: parameters.now)
        guard date.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil else {
            throw APIError.badRequest("date must look like 2026-11-28, today or yesterday.")
        }
        guard let start = SinceParser.date(from: date, now: parameters.now),
            let end = Calendar.current.date(byAdding: .day, value: 1, to: start)
        else {
            throw APIError.badRequest("date must be a real day, like 2026-11-28.")
        }
        let visits = try database.moments.windowVisits(from: start, to: end, limit: 500).map {
            var visit = $0
            visit.firstSeen = max(visit.firstSeen, start)
            visit.lastSeen = min(visit.lastSeen, end.addingTimeInterval(-1))
            return visit
        }
        let speech = try database.transcripts.segments(from: start, to: end, withTextOnly: true).map
        {
            var segment = $0
            segment.startedAt = max(segment.startedAt, start)
            segment.endedAt = max(
                segment.startedAt,
                min(segment.endedAt, end.addingTimeInterval(-1))
            )
            return segment
        }
        let recap = DayRecap.markdown(
            day: date,
            visits: visits,
            moments: try database.moments.moments(from: start, to: end),
            away: try database.moments.awayStretches(from: start, to: end),
            speech: speech,
            searches: try searches(from: start, to: end, limit: 15),
            timeZone: .current
        )
        return DigestResponse(date: date, markdown: recap)
    }

    static func day(named text: String, now: Date) -> String {
        let word = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard ["today", "yesterday"].contains(word),
            let start = SinceParser.date(from: word, now: now)
        else { return text }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: start)
    }

    public func control(body: Data) throws -> RecordingState {
        let change = try ControlChange.decode(body)
        do {
            let pauses = change.paused == true
            let endsCallMode = change.callMode == false
            if pauses || endsCallMode {
                let stopped = try recordingControl.update { state in
                    if pauses { state.paused = true }
                    if endsCallMode { state.callMode = false }
                }
                guard change.paused == false || change.callMode == true else { return stopped }
            }
            return try recordingControl.update { state in
                if change.paused == false { state.paused = false }
                if change.callMode == true { state.callMode = true }
            }
        } catch {
            throw APIError(status: 500, code: "control_failed", message: "\(error)")
        }
    }
}
