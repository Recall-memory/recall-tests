import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func insert(
    _ title: String,
    app: String = "com.example.Notes",
    at time: TimeInterval = -30,
    lastSeen: TimeInterval? = nil,
    in database: RecallDatabase
) throws -> Moment {
    let moment = Moment(
        timestamp: now.addingTimeInterval(time),
        appName: "App",
        bundleID: app,
        windowTitle: title,
        text: "ledger \(title)",
        source: .accessibility,
        updatedAt: lastSeen.map { now.addingTimeInterval($0) }
    )
    try database.moments.insert(moment)
    return moment
}

private func seen(_ database: RecallDatabase, app: String? = nil) throws -> [String: Double] {
    let rows = try database.moments.lastSeen(
        from: now.addingTimeInterval(-120),
        through: now.addingTimeInterval(5),
        app: app
    )
    let pages = try database.moments.moments(rowIDs: rows.map(\.row))
    return Dictionary(
        uniqueKeysWithValues: rows.compactMap { row in
            pages[row.row].map {
                ($0.windowTitle, row.time - now.timeIntervalSince1970)
            }
        }
    )
}

@Test func lastSeenPagesAreThoseSeenInTheTimeAskedFor() throws {
    let database = try TempDatabase().openDatabase()
    for (title, time, lastSeen) in [
        ("at the start", -120, nil), ("just before it", -121, nil),
        ("at the end", 5, nil), ("just after it", 6, nil),
        ("open for hours", -9_000, -10), ("closed too early", -9_000, -121),
        ("opened over twelve hours ago", -43_321, -10),
    ] as [(String, TimeInterval, TimeInterval?)] {
        _ = try insert(title, at: time, lastSeen: lastSeen, in: database)
    }

    #expect(try seen(database) == ["at the start": -120, "at the end": 5, "open for hours": -10])
}

@Test func aPageThatGrowsIsSeenLater() throws {
    let database = try TempDatabase().openDatabase()
    var page = try insert("Plan", at: -60, in: database)
    #expect(try seen(database) == ["Plan": -60])

    page.text += " and more"
    page.updatedAt = now.addingTimeInterval(-5)
    try database.moments.update(page)

    #expect(try seen(database) == ["Plan": -5])
}

@Test func lastSeenPagesLeaveOutWhatIsHiddenEmptiedOrFromAnotherApp() throws {
    let database = try TempDatabase().openDatabase()
    _ = try insert("Shown", in: database)
    _ = try insert("Vault", app: "com.example.Vault", in: database)
    _ = try insert("Recall", app: OwnApp.bundleID, in: database)
    var emptied = try insert("Emptied", in: database)
    emptied.windowTitle = ""
    emptied.text = ""
    try database.moments.update(emptied)
    let hiding = database.hiding(ShareFilter(bundleIDs: ["com.example.Vault"]))

    #expect(try seen(database) == ["Shown": -30, "Vault": -30])
    #expect(try seen(hiding) == ["Shown": -30])
    #expect(try seen(database, app: "com.example.Vault") == ["Vault": -30])
    #expect(try seen(hiding, app: "com.example.Vault").isEmpty)
}
