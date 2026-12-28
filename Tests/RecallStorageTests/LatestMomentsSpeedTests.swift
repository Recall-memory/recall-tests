import Foundation
import RecallCore
import Testing

@testable import RecallStorage

@Test(.serialized, arguments: [(200_000, 20), (50_000, 4_000)])
func theNewestPagesOfALongHistoryAreTimed(rows: Int, length: Int) throws {
    let temp = try TempDatabase()
    let database = try temp.openDatabase()
    let end = 1_800_000_000.0
    let step = 365.0 * 86_400 / Double(rows)
    try database.database.execute(
        """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
        INSERT INTO moments
            (id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
        SELECT printf('%08X-0000-4000-8000-%012X', i, i), \(end) - (\(rows) - i + 1) * \(step),
               'App ' || (i % 20), 'example.app' || (i % 20), 'Window ' || (i % 500), NULL,
               i || printf('%.*c', \(length), 'x'), 'accessibility', \(end) - (\(rows) - i + 0.5) * \(step)
        FROM n
        """
    )
    let until = Date(timeIntervalSince1970: end)
    let hiding = database.hiding(ShareFilter(bundleIDs: ["example.app3"]))
    for (name, span) in [("10 minutes", 600.0), ("month", 28 * 86_400.0), ("year", 366 * 86_400.0)]
    {
        for (rules, store) in [("open", database.moments), ("hidden app", hiding.moments)] {
            func time(_ body: () throws -> [Moment]) rethrows -> (count: Int, best: Int, worst: Int)
            {
                var count = 0
                var times: [Double] = []
                for _ in 0..<3 {
                    let start = ProcessInfo.processInfo.systemUptime
                    count = try body().count
                    times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                }
                return (count, Int(times.min() ?? 0), Int(times.max() ?? 0))
            }
            let since = until.addingTimeInterval(-span)
            let old = try time {
                try store.moments(from: since, to: until, limit: 30, newestFirst: true)
            }
            let new = try time { try store.latestMoments(from: since, to: until, limit: 30) }
            let app = try time {
                try store.latestMoments(from: since, to: until, app: "App 7", limit: 30)
            }
            #expect(new.count == old.count)
            for (query, result) in [("old", old), ("new", new), ("new with app", app)] {
                print(
                    "LATEST \(rows) pages of \(length), \(name), \(rules), \(query): "
                        + "\(result.count) rows, "
                        + "\(result.best) to \(result.worst) ms"
                )
            }
        }
    }
    print("LATEST COMPLETE \(rows) pages of \(length)")
}
