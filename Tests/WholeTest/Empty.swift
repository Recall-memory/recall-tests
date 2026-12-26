import Foundation
import RecallCore

@testable import RecallKit
@testable import RecallStorage

func emptyPages(_ root: URL, records: Int, how: String) throws {
    precondition(root.path.contains("recall-hunt-data"))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let keys = FileKeys(root.appendingPathComponent("keys.json")), data = root.appendingPathComponent("data"), now = Date()
    let database = try RecallDatabase.open(in: data, keyStore: keys), media = try EncryptedFileStore.open(in: data, keyStore: keys)
    var r = RNG(s: 77)
    func add(_ n: Int, from: Double, to: Double) throws {
        for i in 0..<n {
            let words = (0..<220).map { _ in String(Int.random(in: 1000...60000, using: &r), radix: 36) }.joined(separator: " ")
            let at = now.addingTimeInterval((from + (to - from) * Double(i) / Double(n)) * 86400)
            try database.moments.insert(Moment(timestamp: at, appName: "Notes", bundleID: "com.example.notes", windowTitle: "page \(i)", text: words, source: .accessibility))
        }
    }
    func pragma(_ name: String) throws -> Int64 {
        let s = try database.database.prepare("PRAGMA " + name)
        guard try s.step() else { return -1 }
        return s.int64(at: 0)
    }
    func show(_ what: String) throws {
        func size(_ end: String) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: data.appendingPathComponent(RecallDatabase.fileName + end).path))?[.size] as? NSNumber)?.int64Value ?? 0 }
        let bytes = try database.databaseBytes(), empty = try pragma("freelist_count") * pragma("page_size")
        print("EMPTY \(how) \(records) \(what): Recall counts \(bytes.text + bytes.vectors), file \(size("")), journal \(size("-wal")), empty \(empty)")
    }
    func count(_ sql: String, _ date: Date) throws -> Int64 {
        let s = try database.database.prepare(sql)
        try s.bind(date, at: 1)
        return try s.step() ? s.int64(at: 0) : 0
    }
    let days = Double(option("days") ?? "80")!, part = Int64(option("part") ?? "60")!
    try add(records, from: -days, to: -0.001)
    _ = try database.purgeDeletedContent(textDeleted: false)
    try show("full")
    let used = try database.databaseBytes(), times = Int(option("cleanups") ?? "2")!
    var policy = RetentionPolicy(videoDays: 90, audioDays: 90, textDays: nil, budgetBytes: nil)
    switch how {
    case "age": policy.textDays = 40
    case "limit", "daily": policy.budgetBytes = (used.text + used.vectors) * part / 100; policy.deletesOldTextWhenFull = true
    default: throw Odd("age, limit or daily")
    }
    var all = 0, needless = 0, tooNew: Int64 = 0, unmet = 0
    for n in 1...times {
        let at = now.addingTimeInterval(Double(n - 1) * 21600), young = at.addingTimeInterval(-86400)
        if how == "daily", n > 1 {
            try add(Int(Double(records) / days / 4), from: Double(n - 2) / 4 + 0.001, to: Double(n - 1) / 4 - 0.001)
            _ = try database.purgeDeletedContent(textDeleted: false)
        }
        let had = try count("SELECT count(*) FROM moments WHERE timestamp > ?", young), rows = try count("SELECT count(*) FROM moments WHERE timestamp < ?", .distantFuture)
        let report = try RetentionJob(database: database, mediaFolder: MediaFolder(dataDirectory: data), policy: policy, mediaFiles: LazyMediaFiles { media }, lastCleanup: nil, freeSpace: { _ in 800_000_000_000 }).run(now: at)
        let left = try count("SELECT count(*) FROM moments WHERE timestamp > ?", young), rest = try count("SELECT count(*) FROM moments WHERE timestamp < ?", .distantFuture)
        let went = Int(rows - rest), before = report.budget?.before ?? 0, after = report.budget?.after ?? 0, limit = policy.budgetBytes ?? 0
        if n > 1 { all += went }
        tooNew += had - left
        if limit > 0, before <= limit { needless += went }
        if limit > 0, after > limit { unmet += 1 }
        print("EMPTY \(how) \(records) cleanup \(n): \(went) of \(rows) entries went, \(had - left) of them from the last 24 hours, limit \(limit), Recall says \(before) before and \(after) after (\(after - limit) over), short \(report.budget?.shortfall == nil ? "no" : "yes"), errors \(report.fileErrors + (report.budget?.errors ?? []))")
        if n < 3 || n == times { try show("after cleanup \(n)") }
    }
    print("SETTLE \(how) \(records): \(all) entries went in cleanups 2 to \(times), \(needless) while Recall was already under the limit, \(tooNew) from the last 24 hours, \(unmet) of \(times) cleanups ended over the limit")
}
