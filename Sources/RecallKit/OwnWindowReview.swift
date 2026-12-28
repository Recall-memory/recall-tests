import Foundation
import RecallCore
import RecallScreen
import RecallStorage

public struct OwnWindowView: Equatable, Sendable {
    public var windowID: UInt32
    public var title: String
    public var text: String
    public var moments: [Moment]
    public var transcripts: [TranscriptRecord]
    public var spans: [ClosedRange<Date>]
    public var frames: [FrameRecord]
    public var needsMore: Bool

    public init(
        windowID: UInt32,
        title: String,
        text: String,
        moments: [Moment] = [],
        transcripts: [TranscriptRecord] = [],
        spans: [ClosedRange<Date>] = [],
        frames: [FrameRecord] = [],
        needsMore: Bool = false
    ) {
        self.windowID = windowID
        self.title = title
        self.text = text
        self.moments = moments
        self.transcripts = transcripts
        self.spans = spans
        self.frames = frames
        self.needsMore = needsMore
    }
}

public struct OwnWindowReview: Sendable {
    private static let day: TimeInterval = 86_400

    static func copyLife(textDays: Int?) -> TimeInterval {
        min(7 * day, Double(textDays ?? 14) * day / 2)
    }

    static func oldestShown(textDays: Int?, now: Date) -> Date {
        guard let textDays else { return .distantPast }
        return now.addingTimeInterval(copyLife(textDays: textDays) - Double(textDays) * day)
    }

    static func oldestVideo(videoDays: Int, now: Date) -> Date {
        now.addingTimeInterval(-Double(videoDays) * day / 2)
    }

    struct Speech: Hashable {
        let id: Int64?
        let stream: AudioStream
        let startedAt: Date

        init(_ record: TranscriptRecord) {
            id = record.id
            stream = record.stream
            startedAt = record.startedAt
        }
    }

    struct Sources: Equatable {
        var moments: Set<UUID> = []
        var transcripts: Set<Speech> = []

        func isMissing(from later: Sources) -> Bool {
            !moments.isSubset(of: later.moments) || !transcripts.isSubset(of: later.transcripts)
        }
    }

    private let database: RecallDatabase
    private let kept: RecallDatabase
    private let mediaFiles: LazyMediaFiles
    let dataDirectory: URL
    private let hardware: HardwareTier

    public init(context: CaptureContext) {
        self.init(
            database: context.database,
            mediaFiles: context.mediaFiles,
            dataDirectory: context.dataDirectory,
            hardware: context.hardware
        )
    }

    init(
        database: RecallDatabase,
        mediaFiles: LazyMediaFiles,
        dataDirectory: URL,
        hardware: HardwareTier
    ) {
        self.database = database
        kept = database.hiding(ShareFilter())
        self.mediaFiles = mediaFiles
        self.dataDirectory = dataDirectory
        self.hardware = hardware
    }

    private struct Rules {
        var exclusions: ExclusionList
        var hidden: ShareFilter
        var more: Bool
        var pictures: PictureRules

        var takesPicturesWithNoList: Bool { more }

        func accepts(
            _ rules: RecordedRules?,
            beside apps: [String],
            browserWindows: Int
        ) -> Bool {
            if more, rules == nil { return true }
            return pictures.leftOutEverything(
                beside: apps,
                browserWindows: browserWindows,
                by: rules
            )
        }

        func mayBeInPicture(_ moment: Moment) -> Bool {
            OwnApp.isRecall(moment.bundleID)
                || !exclusions.leavesOutOfVideo(bundleID: moment.bundleID)
        }

        func allows(_ moment: Moment) -> Bool {
            guard !moment.bundleID.isEmpty, !OwnApp.isRecall(moment.bundleID),
                exclusions.exclusionReason(
                    bundleID: moment.bundleID,
                    windowTitle: moment.windowTitle,
                    url: moment.url
                ) == nil,
                !hidden.hides(
                    bundleID: moment.bundleID,
                    url: moment.url,
                    at: moment.timestamp,
                    through: max(moment.timestamp, moment.updatedAt ?? moment.timestamp)
                )
            else { return false }
            guard let url = moment.url else {
                return !BrowserURLReader.isBrowser(bundleID: moment.bundleID)
            }
            return hidden.hosts.isEmpty || URL(string: url)?.host()?.isEmpty == false
        }

        func allowsUnproven(_ apps: VisibleApps, recordedUnder rules: RecordedRules?) -> Bool {
            accepts(rules, beside: apps.bundleIDs, browserWindows: apps.browserWindows)
                && !apps.bundleIDs.contains(where: exclusions.leavesOutOfVideo)
        }

        func allows(
            _ apps: VisibleApps,
            recordedUnder rules: RecordedRules?,
            from start: Date,
            to end: Date,
            showingRecall: Bool
        ) -> Bool {
            let mayBrowse =
                apps.browserWindows > 0
                || apps.bundleIDs.contains { BrowserURLReader.isBrowser(bundleID: $0) }
            guard !mayBrowse || hidden.hosts.isEmpty,
                accepts(rules, beside: apps.bundleIDs, browserWindows: apps.browserWindows)
            else { return false }
            return apps.bundleIDs.allSatisfy { app in
                if showingRecall, OwnApp.isRecall(app) { return true }
                return !app.isEmpty && !OwnApp.isRecall(app)
                    && !exclusions.leavesOutOfVideo(bundleID: app)
                    && !hidden.hides(bundleID: app, url: nil, at: start, through: end)
            }
        }
    }

    public func allows(_ view: OwnWindowView, more: Bool = false, now: Date = Date()) throws
        -> Bool
    {
        try allows(
            view,
            under: ConfigFile.load(dataDirectory: dataDirectory),
            more: more,
            now: now
        )
    }

    func allows(
        _ view: OwnWindowView,
        under config: RecallConfig,
        more: Bool = false,
        now: Date = Date()
    ) throws -> Bool {
        guard more || !view.needsMore else { return false }
        let rules = Rules(
            exclusions: config.exclusions,
            hidden: config.claudeHidden,
            more: more,
            pictures: PictureRules(config.exclusions, config: config)
        )
        let policy = RetentionPolicy.resolve(config: config, hardware: hardware)
        let oldest = Self.oldestShown(textDays: policy.textDays, now: now)
        guard view.moments.allSatisfy({ (oldest...now).contains($0.timestamp) }),
            view.transcripts.allSatisfy({ (oldest...now).contains($0.startedAt) }),
            view.frames.allSatisfy({ $0.capturedAt <= now }),
            view.spans.allSatisfy({ $0.lowerBound >= oldest })
        else { return false }
        guard
            config.exclusions.exclusionReason(
                bundleID: OwnApp.bundleID,
                windowTitle: view.title,
                url: nil
            ) == nil
        else { return false }
        for shown in view.moments {
            guard try allows(shown, rules: rules),
                let rowID = try database.moments.rowID(for: shown.id),
                let stored = try database.moments.moments(rowIDs: [rowID])[rowID],
                !stored.isEmptied, try allows(stored, rules: rules)
            else { return false }
        }
        for start in stride(from: 0, to: view.transcripts.count, by: 500) {
            let end = min(start + 500, view.transcripts.count)
            let shown = view.transcripts[start..<end]
            let stored = try database.transcripts.segments(ids: shown.compactMap(\.id))
            guard
                shown.allSatisfy({ record in
                    record.id.flatMap { stored[$0] }?.isSameSpeech(as: record) == true
                })
            else { return false }
        }
        let oldestVideo = Self.oldestVideo(videoDays: policy.videoDays, now: now)
        return try view.spans.allSatisfy { try allows($0, rules: rules) }
            && view.frames.allSatisfy { try allows($0, rules: rules, oldestVideo: oldestVideo) }
    }

    static func lacksOnlyItsApps(_ answer: CoverageAnswer?) -> Bool {
        switch answer {
        case nil, .unknown(.noRecord): true
        case .kept(let evidence): !evidence.restriction.isLocalOnly && evidence.apps == nil
        case .pending, .missing, .blocked, .unknown: false
        }
    }

    func sources(of view: OwnWindowView) throws -> Sources {
        var found = Sources()
        for span in view.spans {
            let end = span.upperBound.addingTimeInterval(0.001)
            let moments = try kept.moments.moments(
                from: span.lowerBound,
                to: end,
                withText: false
            )
            found.moments.formUnion(moments.map(\.id))
            let transcripts = try database.transcripts.segments(from: span.lowerBound, to: end)
            found.transcripts.formUnion(transcripts.map(Speech.init))
        }
        return found
    }

    private func allows(_ moment: Moment, rules: Rules) throws -> Bool {
        guard rules.more, OwnApp.isRecall(moment.bundleID) else { return rules.allows(moment) }
        guard let row = try database.moments.rowID(for: moment.id) else { return false }
        return try database.showsWindowCopy(row: row, under: rules.hidden)
    }

    private func allows(
        _ span: ClosedRange<Date>,
        rules: Rules,
        inPicture: Bool = false
    ) throws -> Bool {
        let end = span.upperBound.addingTimeInterval(0.001)
        let all = try database.moments.moments(from: span.lowerBound, to: end, withText: false)
        let left = try kept.moments.moments(from: span.lowerBound, to: end, withText: false)
        guard all.count == left.count, !inPicture || all.allSatisfy(rules.mayBeInPicture) else {
            return false
        }
        return try all.allSatisfy { try allows($0, rules: rules) }
    }

    private func allows(_ frame: FrameRecord, rules: Rules, oldestVideo: Date) throws -> Bool {
        guard let id = frame.id, let stored = try database.video.frame(id: id), stored == frame,
            stored.capturedAt >= oldestVideo, try kept.video.frame(id: id) != nil
        else { return false }
        var showsRecall = false
        if let rowID = stored.momentRowID {
            guard let moment = try database.moments.moments(rowIDs: [rowID])[rowID],
                try allows(moment, rules: rules), rules.mayBeInPicture(moment)
            else { return false }
            showsRecall = OwnApp.isRecall(moment.bundleID)
        }
        let time = stored.capturedAt
        let around = time.addingTimeInterval(-2)...time.addingTimeInterval(2)
        guard try allows(around, rules: rules, inPicture: true) else { return false }
        let reader = CoverageReader(database: database, files: mediaFiles)
        let answers = try reader.coverage(
            from: time.addingTimeInterval(-0.001),
            to: time.addingTimeInterval(0.001),
            displayID: stored.displayID
        )
        let instant = time.addingTimeInterval(CoverageLimits.timeTolerance)
        let shown = answers.first { $0.start <= instant && $0.end > instant }
        let own = try reader.origin(of: stored)
        if rules.takesPicturesWithNoList, Self.lacksOnlyItsApps(shown?.answer),
            Self.lacksOnlyItsApps(own)
        {
            for case .kept(let evidence)? in [shown?.answer, own] {
                guard let seen = evidence.seenApps else { continue }
                guard rules.allowsUnproven(seen, recordedUnder: evidence.rules) else {
                    return false
                }
            }
            guard case .kept(let evidence) = own, evidence.seenApps == nil else { return true }
            return rules.accepts(evidence.rules, beside: [], browserWindows: 1)
        }
        guard let shown else { return false }
        return [shown.answer, own].allSatisfy { answer in
            guard case .kept(let evidence) = answer, !evidence.restriction.isLocalOnly,
                let apps = evidence.apps
            else { return false }
            return rules.allows(
                apps,
                recordedUnder: evidence.rules,
                from: shown.start,
                to: shown.end,
                showingRecall: showsRecall
            )
        }
    }
}
