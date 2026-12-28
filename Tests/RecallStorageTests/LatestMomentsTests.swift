import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3_600
private let day: TimeInterval = 86_400

private struct Page {
    let moment: Moment
    let order: Int

    func seen(until end: Date) -> Date { min(moment.updatedAt ?? moment.timestamp, end) }
}

private struct Pages {
    let temp: TempDatabase
    let database: RecallDatabase

    init() throws {
        temp = try TempDatabase()
        database = try temp.openDatabase()
    }

    @discardableResult
    func add(
        from start: TimeInterval,
        until end: TimeInterval? = nil,
        app: String = "Notes",
        bundle: String = "example.notes",
        url: String? = nil,
        text: String = "plan"
    ) throws -> Moment {
        let moment = Moment(
            timestamp: now + start,
            appName: app,
            bundleID: bundle,
            windowTitle: text.isEmpty ? "" : "Plan",
            url: url,
            text: text,
            source: .accessibility,
            updatedAt: end.map { now + $0 }
        )
        try database.moments.insert(moment)
        return moment
    }

    func latest(
        since start: TimeInterval,
        until end: TimeInterval = 0,
        app: String? = nil,
        limit: Int = 30,
        rows: Int = 2_000,
        hiding filter: ShareFilter = ShareFilter(),
        betweenReads: () throws -> Void = {}
    ) throws -> [UUID] {
        try database.hiding(filter).moments.latestMoments(
            from: now + start,
            to: now + end,
            app: app,
            limit: limit,
            rowsAtATime: rows,
            betweenReads: betweenReads
        ).map(\.id)
    }
}

private func expected(
    _ pages: [Page],
    since start: TimeInterval,
    until end: TimeInterval,
    app: String?,
    limit: Int,
    hiding filter: ShareFilter
) -> [UUID] {
    let (from, to) = (now + start, now + end)
    return pages.filter { page in
        let moment = page.moment
        let last = moment.updatedAt ?? moment.timestamp
        return moment.timestamp < to && last >= from && !moment.isEmptied
            && (app == nil ? !OwnApp.isRecall(moment.bundleID) : moment.appName == app)
            && !filter.hides(
                bundleID: moment.bundleID,
                url: moment.url,
                at: moment.timestamp,
                through: last
            )
    }.sorted { left, right in
        let seen = (left.seen(until: to), right.seen(until: to))
        if seen.0 != seen.1 { return seen.0 > seen.1 }
        if left.moment.timestamp != right.moment.timestamp {
            return left.moment.timestamp > right.moment.timestamp
        }
        return left.order > right.order
    }.prefix(limit).map(\.moment.id)
}

private func history(seed: UInt64) throws -> (Pages, [Page]) {
    let store = try Pages()
    var random = SeededGenerator(seed: seed)
    var pages: [Page] = []
    var time = -40 * day
    while time < 0 {
        let tied = Int.random(in: 0..<8, using: &random) == 0
        let length = tied ? 0 : Double.random(in: 0...3_000, using: &random)
        let kind = Int.random(in: 0..<10, using: &random)
        let moment = try store.add(
            from: time,
            until: Bool.random(using: &random) && !tied ? time + length : nil,
            app: kind < 3 ? "Vault" : kind == 3 ? OwnApp.name : "Notes",
            bundle: kind < 3 ? "example.vault" : kind == 3 ? OwnApp.bundleID : "example.notes",
            url: kind == 4 ? "https://bank.example/\(pages.count)" : nil,
            text: kind == 5 ? "" : "plan \(pages.count)"
        )
        pages.append(Page(moment: moment, order: pages.count))
        time += tied ? 0 : length + Double.random(in: 0...9_000, using: &random)
    }
    return (store, pages)
}

private let filters = [
    ShareFilter(), ShareFilter(bundleIDs: ["example.vault"]), ShareFilter(hosts: ["bank.example"]),
    ShareFilter(intervals: [
        AppHideInterval(bundleID: "example.notes", start: now - 3 * day, end: now - hour)
    ]),
]

struct LatestMomentsTests {
    @Test(arguments: 1...6)
    func theNewestPagesAreTheSameAsFromTheWholeHistory(seed: UInt64) throws {
        let (store, pages) = try history(seed: seed)
        let spans: [(since: TimeInterval, until: TimeInterval)] = [
            (-600, 0), (-6 * hour, 0), (-day, 0), (-2 * day, 0), (-30 * day, 0), (-400 * day, 0),
            (-2 * day, -day), (-20 * day, -10 * day), (-9 * day - 60, -9 * day),
        ]
        for filter in filters {
            for app in [nil, "Vault", "Notes", OwnApp.name] {
                for span in spans {
                    for (limit, rows) in [(1, 1), (5, 3), (30, 50), (30, 2_000), (5_000, 7)] {
                        let found = try store.latest(
                            since: span.since,
                            until: span.until,
                            app: app,
                            limit: limit,
                            rows: rows,
                            hiding: filter
                        )
                        let wanted = expected(
                            pages,
                            since: span.since,
                            until: span.until,
                            app: app,
                            limit: limit,
                            hiding: filter
                        )
                        #expect(
                            found == wanted,
                            "seed \(seed), \(span), \(app ?? "any app"), limit \(limit), \(filter)"
                        )
                    }
                }
            }
        }
    }

    @Test(arguments: 1...3)
    func theFirstPagesAfterATimeAreTheSameAsFromTheWholeHistory(seed: UInt64) throws {
        let (store, pages) = try history(seed: seed)
        let spans: [(since: TimeInterval, until: TimeInterval)] = [
            (-600, 0), (-2 * day, 0), (-20 * day, -10 * day), (-400 * day, 0), (0, -day),
        ]
        for filter in filters {
            for app in [nil, "Vault", "Notes", OwnApp.name] {
                for span in spans {
                    for (limit, rows) in [(1, 1), (5, 3), (30, 50), (5_000, 7)] {
                        let (from, to) = (now + span.since, now + span.until)
                        let found = try store.database.hiding(filter).moments.firstMoments(
                            from: from,
                            to: to,
                            app: app,
                            limit: limit,
                            rowsAtATime: rows,
                            betweenReads: {}
                        ).map(\.id)
                        let wanted = pages.filter { page in
                            let moment = page.moment
                            return moment.timestamp >= from && moment.timestamp < to
                                && !moment.isEmptied
                                && (app == nil
                                    ? !OwnApp.isRecall(moment.bundleID) : moment.appName == app)
                                && !filter.hides(
                                    bundleID: moment.bundleID,
                                    url: moment.url,
                                    at: moment.timestamp,
                                    through: moment.updatedAt ?? moment.timestamp
                                )
                        }.prefix(limit).map(\.moment.id)
                        #expect(
                            found == wanted,
                            "seed \(seed), \(span), \(app ?? "any app"), limit \(limit), \(filter)"
                        )
                    }
                }
            }
        }
    }

    @Test func manyPagesFromTheSameMomentAreAllReadOnce() throws {
        let store = try Pages()
        var ids: [UUID] = []
        for index in 0..<12 {
            ids.append(try store.add(from: index < 9 ? -hour : -hour + Double(index)).id)
        }
        let found = try store.database.moments.firstMoments(
            from: now - hour,
            to: now,
            limit: 30,
            rowsAtATime: 2,
            betweenReads: {}
        ).map(\.id)
        #expect(found == ids)
    }

    @Test func aPageOpenedBeforeTheTimeIsFound() throws {
        let store = try Pages()
        let early = try store.add(from: -2 * day - 3 * hour, until: -2 * day + hour)
        #expect(try store.latest(since: -2 * day) == [early.id])
        let across = try store.add(from: -day - hour, until: -day + hour)
        #expect(try store.latest(since: -2 * day) == [across.id, early.id])
        #expect(try store.latest(since: -600).isEmpty)
        let open = try store.add(from: -30 * 60, until: -1)
        #expect(try store.latest(since: -600) == [open.id])
        #expect(try store.latest(since: -600, app: "notes") == [open.id])
    }

    @Test func aPageStillOpenTodayCountsForYesterday() throws {
        let store = try Pages()
        let short = try store.add(from: -26 * hour, until: -25 * hour)
        let open = try store.add(from: -28 * hour, until: -hour)
        let today = try store.add(from: -23 * hour, until: -22 * hour)
        #expect(try store.latest(since: -2 * day, until: -day) == [open.id, short.id])
        #expect(try store.latest(since: -day) == [open.id, today.id])
    }

    @Test func aPageOpenForOverADayCanBeMissing() throws {
        let store = try Pages()
        try store.add(from: -26 * hour, until: 0)
        #expect(try store.latest(since: -600).isEmpty)
        #expect(try store.latest(since: -3 * hour).count == 1)
    }

    @Test func enoughNewPagesCanLeaveOutOneFromJustBeforeTheLastDay() throws {
        let store = try Pages()
        let across = try store.add(from: -day - 600, until: -day + 1_200)
        let first = try store.add(from: -day + 60, until: -day + 120)
        let second = try store.add(from: -hour)
        #expect(try store.latest(since: -2 * day, limit: 2) == [second.id, first.id])
        #expect(
            try store.latest(since: -2 * day, limit: 3) == [second.id, across.id, first.id]
        )
    }

    @Test func anOlderPageSeenLastCanBeMissingBehindLaterStarts() throws {
        let store = try Pages()
        let long = try store.add(from: -100 * hour, until: -90 * hour)
        let second = try store.add(from: -99 * hour, until: -98 * hour)
        let third = try store.add(from: -97 * hour, until: -96 * hour)
        #expect(try store.latest(since: -10 * day, limit: 2) == [third.id, second.id])
        #expect(try store.latest(since: -10 * day, limit: 3) == [long.id, third.id, second.id])
    }

    @Test func aPageThatEndsBeforeItStartsCountsFromItsStart() throws {
        let store = try Pages()
        let oldest = try store.add(from: -52 * hour, until: -51 * hour)
        let older = try store.add(from: -50 * hour, until: -60 * hour, bundle: "example.vault")
        let early = try store.add(from: -1_800, until: -1_740)
        let newest = try store.add(from: -60, until: -2 * hour, bundle: "example.vault")
        #expect(try store.latest(since: -600) == [newest.id])
        #expect(try store.latest(since: -day, limit: 1) == [newest.id])
        #expect(
            try store.latest(since: -3 * day) == [newest.id, early.id, older.id, oldest.id]
        )
        for filter in filters.dropFirst() {
            let found = try store.latest(since: -3 * day, hiding: filter)
            #expect(!found.contains(newest.id) && !found.contains(older.id), "\(filter)")
            #expect(found.first == early.id, "\(filter)")
        }
    }

    @Test func aFullDayAndARareAppAreReadInParts() throws {
        let store = try Pages()
        let rare = try store.add(from: -300 * day, until: -300 * day + 60, app: "Rare")
        try store.database.database.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10000)
            INSERT INTO moments
                (id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
            SELECT printf('%08X-0000-4000-8000-%012X', i, i),
                   1800000000 - CASE WHEN i <= 5000 THEN i * 16 ELSE i * 1600 END,
                   'Notes', 'example.notes', 'Plan', NULL, 'page ' || i, 'accessibility', NULL
            FROM n
            """
        )
        let newest = try store.latest(since: -600)
        #expect(newest.count == 30)
        #expect(newest.first?.uuidString.hasPrefix("00000001") == true)
        var pauses = 0
        let quick = try store.latest(since: -365 * day, betweenReads: { pauses += 1 })
        #expect(quick == newest && pauses == 0)
        let database = store.database
        var late = 0
        let found = try store.latest(
            since: -365 * day,
            app: "Rare",
            rows: 1_000,
            betweenReads: {
                pauses += 1
                guard late == 0 else { return }
                let moment = Moment(
                    timestamp: now + 100 + Double(pauses),
                    appName: "Notes",
                    bundleID: "example.notes",
                    windowTitle: "Plan",
                    text: "saved meanwhile",
                    source: .accessibility
                )
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    defer { done.signal() }
                    do {
                        try database.moments.insert(moment)
                    } catch {
                        Issue.record(error)
                    }
                }
                if done.wait(timeout: .now() + 60) == .timedOut { late += 1 }
            }
        )
        #expect(found == [rare.id])
        #expect(late == 0 && pauses >= 5)
        let saved = try database.moments.recentMoments(
            from: now + 100,
            to: .distantFuture,
            limit: .max
        )
        #expect(saved.count == pauses)
    }

    @Test func aShortTimeDoesNotWalkThroughTheHistory() throws {
        let store = try Pages()
        try store.database.database.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000)
            INSERT INTO moments
                (id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
            SELECT printf('%08X-0000-4000-8000-%012X', i, i), 1800000000 - i * 1500, 'Notes',
                   'example.notes', 'Plan', NULL, 'page ' || i, 'accessibility',
                   1800000000 - i * 1500 + 1400
            FROM n
            """
        )
        func steps(_ body: () throws -> Void) throws -> Int {
            var count = 0
            try store.database.database.whileWanted({ count += 1 }, body)
            return count
        }
        let walk = try steps {
            let all = try store.database.moments.moments(from: now - 600, to: now)
            #expect(all.count == 1)
        }
        #expect(walk > 100)
        for span in [600, 30 * day, 340 * day] {
            let read = try steps {
                let found = try store.latest(since: -span)
                #expect(found.count == (span == 600 ? 1 : 30))
            }
            #expect(read <= 20, "\(span)")
        }
    }
}
