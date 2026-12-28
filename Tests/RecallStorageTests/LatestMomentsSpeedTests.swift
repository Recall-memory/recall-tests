import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

private struct Span: Sendable {
    let start: Double
    let end: Double

    var milliseconds: Double { (end - start) * 1_000 }

    func shared(with other: Span) -> Double {
        max(0, min(end, other.end) - max(start, other.start)) * 1_000
    }
}

private struct Query {
    let whole: Span
    let pauses: [Span]

    func waiting(for held: [Span]) -> Double {
        held.filter { $0.shared(with: whole) > 0 }.reduce(0) { sum, save in
            let both = Span(start: max(save.start, whole.start), end: min(save.end, whole.end))
            return sum + both.milliseconds - pauses.reduce(0) { $0 + $1.shared(with: both) }
        }
    }
}

private struct Save: Sendable {
    let whole: Span
    let held: Span
}

private final class Saves: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var saves: [Save] = []
    private var failure: (any Error)?

    init(into database: RecallDatabase, after end: Double) {
        let thread = Thread { [self] in
            var count = 0.0
            while !lock.withLock({ stopped }) {
                count += 1
                let moment = Moment(
                    timestamp: Date(timeIntervalSince1970: end + count),
                    appName: "Notes",
                    bundleID: "example.notes",
                    windowTitle: "Saved meanwhile",
                    text: "saved meanwhile",
                    source: .accessibility
                )
                let begun = uptime()
                do {
                    let held = try database.database.locked {
                        let start = uptime()
                        try database.moments.insert(moment)
                        return Span(start: start, end: uptime())
                    }
                    let save = Save(whole: Span(start: begun, end: uptime()), held: held)
                    lock.withLock { saves.append(save) }
                } catch {
                    lock.withLock { failure = error }
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            done.signal()
        }
        thread.qualityOfService = .default
        thread.start()
    }

    func stop() throws -> [Save] {
        lock.withLock { stopped = true }
        done.wait()
        if let failure { throw failure }
        return saves
    }
}

private func shown(_ times: [Double]) -> String {
    let sorted = times.sorted()
    guard let slowest = sorted.last else { return "none" }
    return "\(sorted.count) times, middle \(Int(sorted[sorted.count / 2])) ms, "
        + "slowest \(Int(slowest)) ms"
}

private func say(_ line: String) {
    FileHandle.standardOutput.write(Data(("LATEST " + line + "\n").utf8))
}

private enum Verdict: String {
    case inside
    case outlier = "ONE OUTLIER"
    case allowed = "inside its own allowance"
    case missed = "MISSED"
}

private func verdict(_ times: [Double], upTo allowance: Double?) -> Verdict {
    let over = times.filter { $0 > 100 }
    if over.isEmpty { return .inside }
    if let allowance { return over.allSatisfy { $0 <= allowance } ? .allowed : .missed }
    return over.count == 1 && over[0] <= 250 ? .outlier : .missed
}

@Test(
    .serialized,
    arguments: [
        (200_000, 20, 0), (200_000, 4_000, 0), (200_000, 4_000, 5_000), (200_000, 4_000, 200_000),
    ]
)
func theNewestPagesOfALongHistoryAreTimed(rows: Int, length: Int, today: Int) throws {
    say("LIMIT without saves: the whole time at most 100 ms")
    say("LIMIT with saves: without waiting for a save at most 100 ms, the whole at most 250")
    say("LIMIT one outlier in 20 a line, up to 250 ms, in at most three lines of all histories")
    say("LIMIT a rare app over a month, 31 or 15.5 days: 500 ms, with full days 1000 ms")
    say("LIMIT no save over 250 ms anywhere")
    say("CORES \(ProcessInfo.processInfo.activeProcessorCount), everything warm")
    let temp = try TempDatabase()
    let database = try temp.openDatabase()
    let end = 1_800_000_000.0
    let day = 86_400.0
    let edge = today > 0 ? day : 0
    let quick = 17.0
    let step = rows > today ? (365 * day - edge) / Double(rows - today) : quick
    try database.database.execute(
        """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
        INSERT INTO moments
            (rowid, id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
        SELECT i, printf('%08X-0000-4000-8000-%012X', i, i), began,
               iif(i % 50000 = 10, 'Rare', 'App ' || (i % 20)), 'example.app' || (i % 20),
               'Window ' || (i % 500), NULL,
               iif(\(today) > 0, '', i || printf('%.*c', \(length), 'x')),
               'accessibility', began + gap / 2
        FROM (
            SELECT i, iif(i > \(rows - today), \(quick), \(step)) AS gap,
                   iif(i > \(rows - today), \(end) - (\(rows) - i + 1) * \(quick),
                       \(end) - \(edge) - (\(rows - today) - i + 1) * \(step)) AS began
            FROM n
        )
        """
    )
    if today > 0 {
        try database.database.execute(
            """
            INSERT INTO text_blocks (id, hash, text)
                SELECT rowid, rowid, rowid || printf('%.*c', \(length), 'x') FROM moments;
            INSERT INTO moment_blocks (moment_rowid, position, block_id)
                SELECT rowid, 0, rowid FROM moments;
            INSERT INTO moments_fts (rowid, text, window_title, app_name, url)
                SELECT moment_rowid, text, window_title, app_name, url FROM moment_texts;
            """
        )
        let newest = try #require(
            try database.moments.recentMoments(
                from: Date(timeIntervalSince1970: end - 600),
                to: Date(timeIntervalSince1970: end),
                limit: 1
            ).first
        )
        #expect(newest.text.count > length)
    }
    let layout =
        today == rows
        ? "in blocks, as saved today, about 5000 every day"
        : today > 0
            ? "in blocks, as saved today, \(today) in the last day" : "in the row, as before"
    let title = "\(rows) pages of \(length) \(layout)"
    let one = database.hiding(ShareFilter(bundleIDs: ["example.app3"])).moments
    let most = database.hiding(
        ShareFilter(bundleIDs: (0..<20).filter { $0 != 5 }.map { "example.app\($0)" })
    ).moments
    let spans = [
        ("10 minutes", 600.0, 0.0, false), ("yesterday", 2 * day, day, false),
        ("month", 28 * day, 0, false), ("year, so its last 31 days", 31 * day, 0, false),
        ("the first after 2 hours ago", 7_200, 3_600, true),
        ("the first in 15.5 days", 31 * day, 15.5 * day, true),
    ]
    let cases: [(name: String, store: MomentStore, app: String?)] = [
        ("nothing hidden", database.moments, nil), ("one app hidden", one, nil),
        ("19 of 20 apps hidden", most, nil), ("one app of 20", database.moments, "App 7"),
        ("a rare app", database.moments, "Rare"),
    ]
    var verdicts: [Verdict] = []
    for (span, from, until, first) in spans {
        for item in cases {
            let line = "\(title), \(span), \(item.name)"
            let isLong = from - until > 15 * day && item.app == "Rare"
            let allowance = isLong ? (today == rows ? 1_000.0 : 500) : nil
            for saving in [false, true] {
                var queries: [Query] = []
                var count = 0
                let saves = saving ? Saves(into: database, after: end) : nil
                for _ in 0..<20 {
                    var pauses: [Span] = []
                    let pause = {
                        let start = uptime()
                        usleep(500)
                        pauses.append(Span(start: start, end: uptime()))
                    }
                    let start = Date(timeIntervalSince1970: end - from)
                    let stop = Date(timeIntervalSince1970: end - until)
                    let begun = uptime()
                    count =
                        first
                        ? try item.store.firstMoments(
                            from: start,
                            to: stop,
                            app: item.app,
                            limit: 30,
                            betweenReads: pause
                        ).count
                        : try item.store.latestMoments(
                            from: start,
                            to: stop,
                            app: item.app,
                            limit: 30,
                            betweenReads: pause
                        ).count
                    queries.append(Query(whole: Span(start: begun, end: uptime()), pauses: pauses))
                    Thread.sleep(forTimeInterval: 0.05)
                }
                let whole = queries.map(\.whole.milliseconds)
                guard let saves else {
                    let result = verdict(whole, upTo: allowance)
                    verdicts.append(result)
                    say("\(line), no saves: \(count) found, \(shown(whole)), \(result.rawValue)")
                    continue
                }
                let saved = try saves.stop()
                let held = saved.map(\.held)
                let own = queries.map { $0.whole.milliseconds - $0.waiting(for: held) }
                var result = verdict(own, upTo: allowance)
                if (whole.max() ?? 0) > allowance ?? 250 { result = .missed }
                let waits = saved.map(\.whole.milliseconds)
                if (waits.max() ?? 0) > 250 { result = .missed }
                verdicts.append(result)
                say(
                    "\(line), with saves: \(count) found, without waiting \(shown(own)), "
                        + "whole \(shown(whole)), \(result.rawValue)"
                )
                say("\(line), with saves: saves \(shown(waits))")
            }
        }
    }
    let outliers = verdicts.filter { $0 == .outlier }.count
    let missed = verdicts.filter { $0 == .missed }.count
    say("SUM \(title): \(verdicts.count) lines, \(outliers) with one outlier, \(missed) missed")
    say("COMPLETE \(title)")
}
