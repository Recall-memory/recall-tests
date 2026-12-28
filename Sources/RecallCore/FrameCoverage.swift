import Foundation

public struct CaptureSessionID: Hashable, Codable, Sendable {
    public let value: UUID

    public init(_ value: UUID = UUID()) {
        self.value = value
    }
}

public enum SampleSource: String, Codable, Sendable {
    case stream
    case snapshot
}

public enum MissReason: String, Codable, CaseIterable, Sendable {
    case filterChanging
    case unjudgedWindow
    case windowAppeared
    case filterSettling
    case holdFull
    case filterFailed
    case copyFailed
    case savingBehind
    case sourceIdle
    case sourceStopped
    case displayChanged
    case clockChanged
    case other
}

public enum BlockReason: String, Codable, CaseIterable, Sendable {
    case privateWindow
    case blockedApp
    case blockedSite
    case addressUnavailable
    case frontChanged
    case unidentifiedApp
    case away
    case paused
}

public enum LocalOnlyReason: String, Codable, CaseIterable, Sendable {
    case addressUnknown
}

public enum FrameRestriction: Codable, Hashable, Sendable {
    case shareable
    case localOnly(LocalOnlyReason)

    public var isLocalOnly: Bool { self != .shareable }
}

public struct VisibleApps: Codable, Hashable, Sendable {
    public var bundleIDs: [String]
    public var browserWindows: Int

    public init(bundleIDs: [String], browserWindows: Int) {
        self.bundleIDs = bundleIDs
        self.browserWindows = browserWindows
    }

    public var isWellFormed: Bool {
        guard !bundleIDs.isEmpty, bundleIDs.count <= CoverageLimits.maxVisibleApps,
            browserWindows >= 0
        else { return false }
        return zip(bundleIDs, bundleIDs.dropFirst()).allSatisfy({ $0 < $1 })
            && bundleIDs.allSatisfy {
                !$0.isEmpty && $0.utf8.count <= CoverageLimits.maxTextBytes
            }
    }

    package static func fitting(
        first: Set<String>,
        then others: Set<String>,
        browserWindows: Int
    ) -> VisibleApps? {
        func usable(_ names: Set<String>) -> [String] {
            names.filter { !$0.isEmpty && $0.utf8.count <= CoverageLimits.maxTextBytes }.sorted()
        }
        let names = usable(first) + usable(others.subtracting(first))
        guard !names.isEmpty else { return nil }
        return VisibleApps(
            bundleIDs: names.prefix(CoverageLimits.maxVisibleApps).sorted(),
            browserWindows: browserWindows
        )
    }

    var witnessBytes: Int {
        bundleIDs.reduce(0) { $0 + $1.utf8.count + 3 }
    }
}

public enum AppAttribution: String, Codable, Sendable {
    case windowListings
    case captureFilter
}

public enum CoverageState: Codable, Equatable, Sendable {
    case fresh(offsetMilliseconds: Int, source: SampleSource)
    case unchanged(since: Date)
    case missing(MissReason)
    case blocked(BlockReason)

    public var isKept: Bool {
        switch self {
        case .fresh, .unchanged: true
        case .missing, .blocked: false
        }
    }
}

public struct CoverageSlot: Codable, Equatable, Sendable {
    public var start: Date
    public var end: Date
    public var elapsedMilliseconds: Int?
    public var state: CoverageState
    public var restriction: FrameRestriction
    public var affectedWindows: [UInt32]
    public var apps: VisibleApps?
    public var seenApps: VisibleApps?

    public var listedApps: VisibleApps? { apps ?? seenApps }

    public init(
        start: Date,
        end: Date,
        elapsedMilliseconds: Int? = nil,
        state: CoverageState,
        restriction: FrameRestriction = .shareable,
        affectedWindows: [UInt32] = [],
        apps: VisibleApps? = nil,
        seenApps: VisibleApps? = nil
    ) {
        self.start = start
        self.end = end
        self.elapsedMilliseconds = elapsedMilliseconds
        self.state = state
        self.restriction = restriction
        self.affectedWindows = affectedWindows
        self.apps = apps
        self.seenApps = seenApps
    }
}

public struct SegmentEvidence: Equatable, Sendable {
    public var session: CaptureSessionID
    public var slots: [CoverageSlot]
    public var attribution: AppAttribution
    public var rules: RecordedRules?

    public init(
        session: CaptureSessionID,
        slots: [CoverageSlot],
        attribution: AppAttribution = .windowListings,
        rules: RecordedRules? = nil
    ) {
        self.session = session
        self.slots = slots
        self.attribution = attribution
        self.rules = rules
    }
}

public struct CoverageMovie: Codable, Equatable, Sendable {
    public var file: String
    public var bytes: Int
    public var width: Int
    public var height: Int
    public var sha256: String

    public init(file: String, bytes: Int, width: Int, height: Int, sha256: String) {
        self.file = file
        self.bytes = bytes
        self.width = width
        self.height = height
        self.sha256 = sha256
    }
}

public enum CoverageLimits {
    public static let version = 1
    public static let maxSlots = 4096
    public static let maxAffectedWindows = 16
    public static let maxVisibleApps = 256
    static let wideVisibleApps = 128
    public static let earlierVisibleApps = 16
    public static let maxAppSets = 256
    public static let maxWitnessBytes = 1 << 19
    public static let maxTextBytes = 255
    public static let maxSegmentSpan: TimeInterval = 600
    public static let maxGapSpan: TimeInterval = 86_400
    public static let maxPageBytes = 1 << 20
    public static let timeTolerance: TimeInterval = 0.0005
}

public enum CoverageProblem: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case badSpan
    case badSlot(Int)
    case overLimit
    case badMovie
    case looserRepeat(Int)
    case evidenceMismatch
}

public struct CoveragePage: Equatable, Sendable {
    public var version: Int
    public var path: String
    public var displayID: UInt32
    public var session: CaptureSessionID
    public var start: Date
    public var end: Date
    public var movie: CoverageMovie?
    public var slots: [CoverageSlot]
    public var attribution: AppAttribution
    public var rules: RecordedRules?
    public private(set) var hasUnreadRules = false

    public init(
        version: Int = CoverageLimits.version,
        path: String,
        displayID: UInt32,
        session: CaptureSessionID,
        start: Date,
        end: Date,
        movie: CoverageMovie?,
        slots: [CoverageSlot],
        attribution: AppAttribution = .windowListings,
        rules: RecordedRules? = nil
    ) {
        self.attribution = attribution
        self.rules = rules
        self.version = version
        self.path = path
        self.displayID = displayID
        self.session = session
        self.start = start
        self.end = end
        self.movie = movie
        self.slots = slots
    }

    public var localOnlyReason: LocalOnlyReason? {
        for slot in slots {
            if case .localOnly(let reason) = slot.restriction { return reason }
        }
        return nil
    }

    public var isLocalOnly: Bool { localOnlyReason != nil }

    public func restriction(of slot: CoverageSlot) -> FrameRestriction {
        guard !slot.restriction.isLocalOnly, let reason = localOnlyReason else {
            return slot.restriction
        }
        return .localOnly(reason)
    }

    public func freshSlot(at time: Date) -> CoverageSlot? {
        slots.first { slot in
            guard case .fresh = slot.state else { return false }
            return abs(slot.start.timeIntervalSince(time)) < CoverageLimits.timeTolerance
        }
    }

    public func check() throws {
        guard version == CoverageLimits.version else {
            throw CoverageProblem.unsupportedVersion(version)
        }
        let longest = movie == nil ? CoverageLimits.maxGapSpan : CoverageLimits.maxSegmentSpan
        guard !path.isEmpty, start < end, end.timeIntervalSince(start) <= longest else {
            throw CoverageProblem.badSpan
        }
        guard !slots.isEmpty, slots.count <= CoverageLimits.maxSlots else {
            throw CoverageProblem.overLimit
        }
        let lists = Set(slots.compactMap(\.apps)).count + Set(slots.compactMap(\.seenApps)).count
        guard lists <= CoverageLimits.maxAppSets else {
            throw CoverageProblem.overLimit
        }
        try checkMovie()
        var previousEnd = start
        var previousOffset = -1
        for (index, slot) in slots.enumerated() {
            guard slot.start < slot.end, slot.start >= previousEnd, slot.end <= end else {
                throw CoverageProblem.badSlot(index)
            }
            previousEnd = slot.end
            try checkWindows(of: slot, at: index)
            switch slot.state {
            case .fresh(let offset, _):
                guard movie != nil, offset > previousOffset else {
                    throw CoverageProblem.badSlot(index)
                }
                previousOffset = offset
            case .unchanged(let since):
                try checkRepeat(slot, since: since, at: index)
            case .missing, .blocked:
                guard slot.restriction == .shareable, slot.affectedWindows.isEmpty,
                    slot.listedApps == nil
                else { throw CoverageProblem.badSlot(index) }
            }
        }
    }

    private func checkMovie() throws {
        let hasFresh = slots.contains {
            if case .fresh = $0.state { return true }
            return false
        }
        guard let movie else {
            if hasFresh { throw CoverageProblem.badMovie }
            return
        }
        let digest = movie.sha256.utf8
        guard hasFresh, !movie.file.isEmpty, movie.bytes > 0, movie.width > 0, movie.height > 0,
            digest.count == 64,
            digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw CoverageProblem.badMovie }
    }

    private func checkWindows(of slot: CoverageSlot, at index: Int) throws {
        let affected = slot.affectedWindows
        guard affected.count <= CoverageLimits.maxAffectedWindows,
            zip(affected, affected.dropFirst()).allSatisfy({ $0 < $1 }),
            affected.isEmpty || slot.restriction.isLocalOnly
        else { throw CoverageProblem.badSlot(index) }
        guard let apps = slot.listedApps else { return }
        guard apps.isWellFormed, slot.apps == nil || slot.seenApps == nil else {
            throw CoverageProblem.badSlot(index)
        }
    }

    public func fittingWitnesses() -> CoveragePage {
        var fitted = self
        var kept: [Bool: Set<VisibleApps>] = [:]
        var count = 0
        var bytes = 0
        for index in fitted.slots.indices {
            let isProven = fitted.slots[index].apps != nil
            guard let apps = fitted.slots[index].listedApps,
                kept[isProven]?.contains(apps) != true
            else { continue }
            let cost = apps.witnessBytes
            guard apps.isWellFormed, count < CoverageLimits.maxAppSets,
                cost <= CoverageLimits.maxWitnessBytes - bytes
            else {
                fitted.slots[index].apps = nil
                fitted.slots[index].seenApps = nil
                continue
            }
            kept[isProven, default: []].insert(apps)
            count += 1
            bytes += cost
        }
        return fitted
    }

    public func withoutWitnesses() -> CoveragePage {
        var bare = self
        for index in bare.slots.indices {
            bare.slots[index].apps = nil
            bare.slots[index].seenApps = nil
        }
        bare.rules = nil
        bare.hasUnreadRules = false
        return bare
    }

    public var hasWitness: Bool { slots.contains { $0.listedApps != nil } }

    private func checkRepeat(_ slot: CoverageSlot, since: Date, at index: Int) throws {
        guard since <= slot.start else { throw CoverageProblem.badSlot(index) }
        guard since >= start.addingTimeInterval(-CoverageLimits.timeTolerance) else { return }
        guard let sample = freshSlot(at: since), sample.start <= slot.start else {
            throw CoverageProblem.badSlot(index)
        }
        if sample.restriction.isLocalOnly && !slot.restriction.isLocalOnly {
            throw CoverageProblem.looserRepeat(index)
        }
    }
}

extension CoveragePage: Codable {
    private struct StoredSlot: Codable {
        var start: Date
        var end: Date
        var elapsedMilliseconds: Int?
        var state: CoverageState
        var restriction: FrameRestriction
        var affectedWindows: [UInt32]
        var apps: Int?
        var wideApps: Int?
        var extendedApps: Int?
        var seenApps: Int?
    }

    private enum CodingKeys: String, CodingKey {
        case version, path, displayID, session, start, end, movie, appSets, wideAppSets, slots
        case attribution, extendedAppSets, seenAppSets, rules
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        path = try values.decode(String.self, forKey: .path)
        displayID = try values.decode(UInt32.self, forKey: .displayID)
        session = try values.decode(CaptureSessionID.self, forKey: .session)
        start = try values.decode(Date.self, forKey: .start)
        end = try values.decode(Date.self, forKey: .end)
        movie = try values.decodeIfPresent(CoverageMovie.self, forKey: .movie)
        let mark = try values.decodeIfPresent(String.self, forKey: .attribution)
        attribution =
            mark == AppAttribution.captureFilter.rawValue ? .captureFilter : .windowListings
        let recorded = try? values.decodeIfPresent(RecordedRules.self, forKey: .rules)
        rules = recorded.flatMap { $0.isWellFormed ? $0 : nil }
        hasUnreadRules =
            rules == nil && values.contains(.rules)
            && (try? values.decodeNil(forKey: .rules)) != true
        let sets = try values.decode([VisibleApps].self, forKey: .appSets)
        let wide = try values.decodeIfPresent([VisibleApps].self, forKey: .wideAppSets) ?? []
        let extended =
            try values.decodeIfPresent([VisibleApps].self, forKey: .extendedAppSets) ?? []
        let seen = try values.decodeIfPresent([VisibleApps].self, forKey: .seenAppSets) ?? []
        guard sets.count <= CoverageLimits.maxAppSets,
            wide.count <= CoverageLimits.maxAppSets - sets.count,
            extended.count <= CoverageLimits.maxAppSets - sets.count - wide.count,
            seen.count
                <= CoverageLimits.maxAppSets - sets.count - wide.count - extended.count,
            sets.allSatisfy({ $0.bundleIDs.count <= CoverageLimits.wideVisibleApps }),
            wide.allSatisfy({ $0.bundleIDs.count <= CoverageLimits.wideVisibleApps })
        else { throw CoverageProblem.overLimit }
        let stored = try values.decode([StoredSlot].self, forKey: .slots)
        guard stored.count <= CoverageLimits.maxSlots else { throw CoverageProblem.overLimit }
        slots = try stored.map { slot in
            let apps: VisibleApps?
            switch (slot.apps, slot.wideApps, slot.extendedApps) {
            case (nil, nil, nil): apps = nil
            case (let index?, nil, nil) where sets.indices.contains(index): apps = sets[index]
            case (nil, let index?, nil) where wide.indices.contains(index): apps = wide[index]
            case (nil, nil, let index?) where extended.indices.contains(index):
                apps = extended[index]
            default: throw CoverageProblem.overLimit
            }
            guard slot.seenApps.map(seen.indices.contains) ?? true else {
                throw CoverageProblem.overLimit
            }
            return CoverageSlot(
                start: slot.start,
                end: slot.end,
                elapsedMilliseconds: slot.elapsedMilliseconds,
                state: slot.state,
                restriction: slot.restriction,
                affectedWindows: slot.affectedWindows,
                apps: apps,
                seenApps: slot.seenApps.map { seen[$0] }
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var sets: [VisibleApps] = []
        var wide: [VisibleApps] = []
        var extended: [VisibleApps] = []
        var seen: [VisibleApps] = []
        var places: [VisibleApps: Int] = [:]
        var seenPlaces: [VisibleApps: Int] = [:]
        let stored = slots.map { slot in
            var place: Int?
            var isWide = false
            var isExtended = false
            if let apps = slot.apps {
                isExtended = apps.bundleIDs.count > CoverageLimits.wideVisibleApps
                isWide = !isExtended && apps.bundleIDs.count > CoverageLimits.earlierVisibleApps
                if let known = places[apps] {
                    place = known
                } else if isExtended {
                    places[apps] = extended.count
                    place = extended.count
                    extended.append(apps)
                } else if isWide {
                    places[apps] = wide.count
                    place = wide.count
                    wide.append(apps)
                } else {
                    places[apps] = sets.count
                    place = sets.count
                    sets.append(apps)
                }
            }
            let seenPlace = slot.seenApps.map { apps in
                if let known = seenPlaces[apps] { return known }
                seenPlaces[apps] = seen.count
                seen.append(apps)
                return seen.count - 1
            }
            return StoredSlot(
                start: slot.start,
                end: slot.end,
                elapsedMilliseconds: slot.elapsedMilliseconds,
                state: slot.state,
                restriction: slot.restriction,
                affectedWindows: slot.affectedWindows,
                apps: isWide || isExtended ? nil : place,
                wideApps: isWide ? place : nil,
                extendedApps: isExtended ? place : nil,
                seenApps: seenPlace
            )
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(path, forKey: .path)
        try values.encode(displayID, forKey: .displayID)
        try values.encode(session, forKey: .session)
        try values.encode(start, forKey: .start)
        try values.encode(end, forKey: .end)
        try values.encodeIfPresent(movie, forKey: .movie)
        try values.encode(sets, forKey: .appSets)
        if !wide.isEmpty { try values.encode(wide, forKey: .wideAppSets) }
        if !extended.isEmpty { try values.encode(extended, forKey: .extendedAppSets) }
        if !seen.isEmpty { try values.encode(seen, forKey: .seenAppSets) }
        if attribution == .captureFilter {
            try values.encode(attribution.rawValue, forKey: .attribution)
        }
        try values.encodeIfPresent(rules, forKey: .rules)
        try values.encode(stored, forKey: .slots)
    }
}
