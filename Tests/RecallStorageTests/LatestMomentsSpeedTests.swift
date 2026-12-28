import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private final class Saves: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var times: [Double] = []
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
                let begun = ProcessInfo.processInfo.systemUptime
                do {
                    try database.moments.insert(moment)
                } catch {
                    lock.withLock { failure = error }
                    break
                }
                let waited = (ProcessInfo.processInfo.systemUptime - begun) * 1_000
                lock.withLock { times.append(waited) }
                Thread.sleep(forTimeInterval: 0.02)
            }
            done.signal()
        }
        thread.qualityOfService = .default
        thread.start()
    }

    func stop() throws -> [Double] {
        lock.withLock { stopped = true }
        done.wait()
        if let failure { throw failure }
        return times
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

private func over(_ times: [Double]) -> String {
    (times.max() ?? 0) > 100 ? ", OVER 100 ms" : ""
}

private func throughTheWordIndex(_ app: String, in database: Database) throws -> (Int, Double) {
    let begun = ProcessInfo.processInfo.systemUptime
    let statement = try database.prepare(
        """
        SELECT count(*) FROM (
            SELECT m.timestamp FROM moments_fts JOIN moments AS m ON m.rowid = moments_fts.rowid
            WHERE moments_fts MATCH ?1 AND m.app_name = ?2 COLLATE NOCASE
            ORDER BY m.timestamp DESC LIMIT 30
        )
        """
    )
    try statement.bind("app_name : \"\(app)\"", at: 1)
    try statement.bind(app, at: 2)
    let count = try statement.step() ? Int(statement.int64(at: 0)) : 0
    return (count, (ProcessInfo.processInfo.systemUptime - begun) * 1_000)
}

@Test(.serialized, arguments: [(200_000, 20, 0), (200_000, 4_000, 0), (200_000, 4_000, 5_000)])
func theNewestPagesOfALongHistoryAreTimed(rows: Int, length: Int, today: Int) throws {
    say("LIMIT slowest query at most 100 ms on every line, also a rare app; saves are only marked")
    say("CORES \(ProcessInfo.processInfo.activeProcessorCount), everything warm")
    let temp = try TempDatabase()
    let database = try temp.openDatabase()
    let end = 1_800_000_000.0
    let day = 86_400.0
    let edge = today > 0 ? day : 0
    let step = (365 * day - edge) / Double(rows - today)
    let quick = 17.0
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
        today > 0 ? "in blocks, as saved today, \(today) in the last day" : "in the row, as before"
    let title = "\(rows) pages of \(length) \(layout)"
    for app in ["Rare", "App 7"] {
        let times = try (0..<5).map { _ in try throughTheWordIndex(app, in: database.database) }
        #expect(times[0].0 == (app == "Rare" ? 4 : 30))
        say(
            "\(title), only an idea, \(app) through the word index: \(times[0].0) found, "
                + shown(times.map(\.1))
        )
    }
    let one = database.hiding(ShareFilter(bundleIDs: ["example.app3"])).moments
    let most = database.hiding(
        ShareFilter(bundleIDs: (0..<20).filter { $0 != 5 }.map { "example.app\($0)" })
    ).moments
    let spans = [
        ("10 minutes", 600.0, 0.0), ("yesterday", 2 * day, day), ("month", 28 * day, 0),
        ("year", 366 * day, 0),
    ]
    let cases: [(name: String, store: MomentStore, app: String?)] = [
        ("nothing hidden", database.moments, nil), ("one app hidden", one, nil),
        ("19 of 20 apps hidden", most, nil), ("one app of 20", database.moments, "App 7"),
        ("a rare app", database.moments, "Rare"),
    ]
    for (span, from, until) in spans {
        for item in cases {
            var times: [Double] = []
            var count = 0
            let saves = Saves(into: database, after: end)
            for _ in 0..<5 {
                let begun = ProcessInfo.processInfo.systemUptime
                count = try item.store.latestMoments(
                    from: Date(timeIntervalSince1970: end - from),
                    to: Date(timeIntervalSince1970: end - until),
                    app: item.app,
                    limit: 30
                ).count
                times.append((ProcessInfo.processInfo.systemUptime - begun) * 1_000)
                Thread.sleep(forTimeInterval: 0.1)
            }
            let waits = try saves.stop()
            let line = "\(title), \(span), \(item.name)"
            say("\(line): \(count) found, query \(shown(times))\(over(times))")
            say("\(line): saves meanwhile \(shown(waits))\(over(waits))")
        }
    }
    say("COMPLETE \(title)")
}
