import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private let base = Date(timeIntervalSince1970: 1_800_000_000)
private let filters = [
    ShareFilter(), ShareFilter(bundleIDs: ["com.example.Other"]),
    ShareFilter(bundleIDs: ["com.example.Vault"]), ShareFilter(hosts: ["vault.example"]),
]

@discardableResult
private func read(
    _ app: String,
    at time: TimeInterval,
    until last: TimeInterval? = nil,
    updated: TimeInterval? = nil,
    url: String? = nil,
    in database: RecallDatabase
) throws -> UUID {
    let moment = Moment(
        timestamp: base + time,
        appName: "\(app) app",
        bundleID: app,
        windowTitle: "\(app) window",
        url: url,
        text: "words read at \(time)",
        source: .accessibility,
        updatedAt: updated.map { base + $0 }
    )
    try database.moments.insert(moment)
    for second in stride(from: time, through: last ?? time, by: 10) {
        database.moments.frontPages.saw(moment.id, at: base + second)
    }
    return moment.id
}

private func film(_ frames: [TimeInterval], in database: RecallDatabase) throws {
    try database.insertVideo(
        VideoSegment(
            displayID: 1,
            file: "media/video/day/\(UUID().uuidString).mp4.enc",
            startedAt: base + (frames.min() ?? 0),
            endedAt: base + (frames.max() ?? 0) + 1,
            bytes: 10,
            width: 64,
            height: 36
        ),
        frames: frames.map {
            PendingFrame(capturedAt: base + $0, offsetMilliseconds: Int($0 * 1_000))
        }
    )
}

private func shared(_ database: RecallDatabase, hiding filter: ShareFilter = ShareFilter()) throws
    -> [TimeInterval]
{
    let video = database.hiding(filter).video
    let frames = try video.frames(from: .distantPast, to: .distantFuture)
    let proven = try video.showingOnlyProvenApps().frames(from: .distantPast, to: .distantFuture)
    #expect(Set(proven.compactMap(\.id)).isSubset(of: Set(frames.compactMap(\.id))))
    #expect(try video.frameCount() == frames.count)
    return frames.map { $0.capturedAt.timeIntervalSince(base) }
}

private func linked(_ database: RecallDatabase) throws -> [TimeInterval] {
    try database.video.frames(from: .distantPast, to: .distantFuture)
        .filter { $0.momentRowID != nil }
        .map { $0.capturedAt.timeIntervalSince(base) }
}

private func count(_ sql: String, in database: RecallDatabase) throws -> Int {
    let statement = try database.database.prepare(sql)
    return try statement.step() ? statement.int(at: 0) : 0
}

@Test func thePagesWordsGoAndItsPicturesStay() throws {
    let database = try TempDatabase().openDatabase()
    let vault = try read(
        "com.example.Vault",
        at: 0,
        until: 1_100,
        url: "https://vault.example/key",
        in: database
    )
    try film([0.5, 300, 590, 900], in: database)
    try film([1_050], in: database)

    let deleted = try database.deleteRecords(from: base + 1_000, to: .distantFuture)

    #expect(deleted.moments == 1)
    let left = try #require(
        try database.moments.moments(from: .distantPast, to: .distantFuture).first
    )
    #expect(left.id == vault)
    #expect(left.isEmptied)
    #expect(left.appName == "com.example.Vault app")
    #expect(left.bundleID == "com.example.Vault")
    #expect(left.timestamp == base)
    #expect(try linked(database) == [0.5, 300, 590])
    #expect(try database.video.frameCount() == 4)
    #expect(try count("SELECT count(*) FROM text_blocks", in: database) == 0)
    #expect(try count("SELECT count(*) FROM moment_blocks", in: database) == 0)
    for word in ["words", "window", "vault"] {
        let hits = try count(
            "SELECT count(*) FROM moments_fts WHERE moments_fts MATCH 'text:\(word) OR "
                + "window_title:\(word) OR url:\(word)'",
            in: database
        )
        #expect(hits == 0)
    }
    #expect(try database.moments.search("app").isEmpty)
    try database.database.execute(
        "INSERT INTO moments_fts(moments_fts) VALUES ('integrity-check')"
    )
}

@Test(arguments: [true, false])
func anEmptiedPageIsNotAmongTheBestOrNewestMatches(inOnePass: Bool) throws {
    let database = try TempDatabase().openDatabase()
    let other = try read("com.example.Other", at: -500, in: database)
    try read("com.example.Vault", at: 0, until: 1_100, in: database)
    try film([0.5, 300], in: database)
    func found() throws -> [UUID] {
        let matches = try database.moments.bestAndNewest(
            "app",
            best: 1,
            newest: 10,
            inOnePass: inOnePass
        )
        return (matches.best + matches.newest).map(\.moment.id)
    }
    #expect(try found().count == 2)

    try database.deleteRecords(from: base + 1_000, to: .distantFuture)

    #expect(try database.moments.count() == 2)
    #expect(try found() == [other])
}

@Test func aPageWithoutPicturesLeavesNoEntry() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Vault", at: 0, until: 1_100, in: database)

    #expect(try database.deleteRecords(from: base + 1_000, to: .distantFuture).moments == 1)

    #expect(try database.moments.count() == 0)
}

@Test(arguments: filters)
func anEmptiedPageAndItsPicturesAreNeverShared(filter: ShareFilter) throws {
    let database = try TempDatabase().openDatabase()
    let notes = try read("com.apple.Notes", at: 0, until: 10, in: database)
    let vault = try read(
        "com.example.Vault",
        at: 1_000,
        until: 3_100,
        url: "https://vault.example/key",
        in: database
    )
    try film([1, 5, 998.5, 1_000.5, 1_400, 2_500], in: database)

    try database.deleteRecords(from: base + 3_000, to: .distantFuture)

    #expect(try shared(database, hiding: filter).allSatisfy { $0 < 10 })
    #expect(try linked(database).contains(1_000.5))
    #expect(try database.video.frameCount() == 6)
    let view = database.hiding(filter)
    #expect(try view.moments.rowID(for: vault) == nil)
    #expect(try view.moments.rowID(for: notes) != nil)
    #expect(try view.moments.moments(from: .distantPast, to: .distantFuture).map(\.id) == [notes])
    #expect(try view.moments.newestMoments(since: base, limit: 5).map(\.id) == [notes])
    #expect(try view.moments.rowID(atOrBefore: base + 1_001) == nil)
    #expect(try view.moments.count() == 1)
}

@Test func picturesLongBeforeAnEmptiedPageAreStillShared() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: 0, until: 10, in: database)
    try read("com.example.Vault", at: 1_000, until: 3_100, in: database)
    try film([1, 5, 1_000.5], in: database)

    try database.deleteRecords(from: base + 3_000, to: .distantFuture)

    #expect(try shared(database) == [1, 5])
}

@Test func aPictureTakenJustBeforeAnEmptiedPageWasReadIsNotShared() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: 0, in: database)
    try read("com.example.Vault", at: 5, until: 1_100, in: database)
    try film([0.5, 1.5, 4, 6], in: database)

    try database.deleteRecords(from: base + 1_000, to: .distantFuture)

    #expect(try shared(database).isEmpty)
    #expect(try linked(database) == [0.5, 1.5, 4, 6])
}

@Test func aPageThatChangedDuringThePeriodAlsoKeepsItsOlderPictures() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: 0, updated: 1_050, in: database)
    try film([0.5, 700, 900], in: database)

    #expect(try database.deleteRecords(from: base + 1_000, to: .distantFuture).moments == 1)

    let left = try #require(
        try database.moments.moments(from: .distantPast, to: .distantFuture).first
    )
    #expect(left.isEmptied)
    #expect(left.updatedAt == base + 900)
    #expect(try linked(database) == [0.5, 700, 900])
    #expect(try database.deleteRecords(from: base + 1_000, to: .distantFuture).moments == 0)
}

@Test func anEmptiedEntryLeavesWithItsLastPicture() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Vault", at: 0, until: 1_100, in: database)
    try film([0.5], in: database)
    try database.deleteRecords(from: base + 1_000, to: .distantFuture)

    #expect(try database.moments.delete(from: .distantPast, to: base + 5_000) == 0)
    #expect(try shared(database).isEmpty)
    try database.video.deleteSegments(endedBefore: base + 5_000)
    #expect(try database.moments.delete(from: .distantPast, to: base + 5_000) == 1)
}

@Test(arguments: [false, true])
func theEntryStaysWhileAnUnlinkedPictureIsLeft(expiresLinkedFirst: Bool) throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: -5_000, in: database)
    try read("com.example.Vault", at: 0, until: 9_100, in: database)
    try film(expiresLinkedFirst ? [1, 500] : [650, 700], in: database)
    try film([5_000, 7_000], in: database)
    try database.deleteRecords(from: base + 9_000, to: .distantFuture)
    #expect(try shared(database).isEmpty)

    try database.video.deleteSegments(endedBefore: base + 1_000)
    #expect(try database.moments.delete(from: .distantPast, to: base + 20_000) == 1)
    #expect(try database.video.frameCount() == 2)
    #expect(try shared(database).isEmpty)

    try database.video.deleteSegments(endedBefore: base + 8_000)
    #expect(try database.moments.delete(from: .distantPast, to: base + 20_000) == 1)
    #expect(try database.moments.count() == 0)
}

@Test(arguments: [false, true])
func windowCopiesMadeWhileThePageWasOpenGoWithIt(hasOwnPicture: Bool) throws {
    let database = try TempDatabase().openDatabase()
    func copy(at time: TimeInterval) throws {
        let moment = Moment(
            timestamp: base + time,
            appName: OwnApp.name,
            bundleID: OwnApp.bundleID,
            windowTitle: "Quick Search",
            text: "a window over the page",
            source: .accessibility,
            updatedAt: base + time + 20
        )
        try database.moments.insert(moment)
        _ = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: "media/video/day/copy\(Int(time)).mp4.enc",
                startedAt: base + time,
                endedAt: base + time + 20,
                bytes: 10,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: base + time + 1, offsetMilliseconds: 1_000)],
            showing: [moment.id]
        )
    }
    try copy(at: -1_000)
    let page = try read("com.example.Vault", at: 0, until: 900, in: database)
    if hasOwnPicture { try film([100], in: database) }
    try copy(at: 300)

    let deleted = try database.deleteRecords(from: base + 600, to: .distantFuture)

    #expect(deleted.moments == 2)
    #expect(deleted.copyFiles == ["media/video/day/copy300.mp4.enc"])
    let frames = try database.video.frames(from: .distantPast, to: .distantFuture)
    let times = frames.map { $0.capturedAt.timeIntervalSince(base) }
    #expect(times == (hasOwnPicture ? [-999, 100] : [-999]))
    let left = try database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(left.count == (hasOwnPicture ? 2 : 1))
    #expect(left.first?.windowTitle == "Quick Search")
    #expect(try !database.moments.contains(id: page))
    #expect(try shared(database) == [-999])
}

@Test func aWindowCopyAfterAnEmptiedPageDoesNotUncoverItsPictures() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Vault", at: 0, until: 900, in: database)
    try film([100, 500], in: database)
    try database.deleteRecords(from: base + 700, to: .distantFuture)
    try database.moments.insert(
        Moment(
            timestamp: base + 300,
            appName: OwnApp.name,
            bundleID: OwnApp.bundleID,
            windowTitle: "Settings",
            text: "a later window",
            source: .accessibility
        )
    )

    #expect(try shared(database).isEmpty)
    try database.moments.delete(from: .distantPast, to: base + 200)
    #expect(try database.moments.count() == 2)
    #expect(try shared(database).isEmpty)
}

@Test func aLongerDeleteThatBeginsJustBeforeThePageKeepsItsFirstPictureHidden() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: -500, in: database)
    try read("com.example.Vault", at: 0, until: 900, in: database)
    _ = try database.insertVideo(
        VideoSegment(
            displayID: 1,
            file: "media/video/day/switch.mp4.enc",
            startedAt: base - 5,
            endedAt: base - 0.9,
            bytes: 10,
            width: 64,
            height: 36
        ),
        frames: [PendingFrame(capturedAt: base - 1, offsetMilliseconds: 4_000)]
    )
    try database.deleteRecords(from: base + 600, to: .distantFuture)
    #expect(try shared(database).isEmpty)

    try database.deleteRecords(from: base - 0.5, to: .distantFuture)

    #expect(try database.video.frameCount() == 1)
    #expect(try shared(database).isEmpty)
}

@Test func videoThatOnlyStaysOnThisMacKeepsThePagesPlaceInTimeline() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Browser", at: 0, until: 900, in: database)
    _ = try database.video.insertSegment(
        VideoSegment(
            displayID: 1,
            file: "media/video/day/local.mp4.enc",
            startedAt: base + 100,
            endedAt: base + 400,
            bytes: 10,
            width: 64,
            height: 36
        )
    )

    #expect(try database.deleteRecords(from: base + 600, to: .distantFuture).moments == 1)

    let left = try database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(left.map(\.isEmptied) == [true])
    try database.video.deleteSegments(endedBefore: base + 500)
    try database.moments.delete(from: .distantPast, to: base + 600)
    #expect(try database.moments.count() == 0)
}

@Test func theStorageBudgetKeepsTheEntryWhilePicturesAreLeft() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Vault", at: 0, until: 9_100, in: database)
    try film([1, 500], in: database)
    try film([5_000, 7_000], in: database)
    try database.deleteRecords(from: base + 9_000, to: .distantFuture)

    try database.deleteRecords(from: .distantPast, to: base + 2_000)

    #expect(try database.video.frameCount() == 2)
    #expect(try shared(database).isEmpty)
    try database.deleteRecords(from: .distantPast, to: base + 8_000)
    #expect(try database.moments.count() == 0)
}

@Test func aLongerDeleteRemovesTheEntryAndItsPictures() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.apple.Notes", at: 0, until: 490, in: database)
    try read("com.example.Vault", at: 500, until: 1_100, in: database)
    try film([500.5, 700], in: database)
    try database.deleteRecords(from: base + 1_000, to: .distantFuture)

    try database.deleteRecords(from: base + 400, to: .distantFuture)

    #expect(try database.moments.count() == 0)
    #expect(try database.video.frameCount() == 0)
}

@Test func aFailedDeleteEmptiesNothing() throws {
    let database = try TempDatabase().openDatabase()
    try read("com.example.Vault", at: 0, until: 1_100, in: database)
    try film([0.5], in: database)
    try database.database.execute(
        """
        CREATE TEMP TRIGGER stop_delete BEFORE UPDATE ON moments
        BEGIN SELECT RAISE(ABORT, 'fixture abort'); END
        """
    )

    #expect(throws: StorageError.self) {
        try database.deleteRecords(from: base + 1_000, to: .distantFuture)
    }

    #expect(try database.moments.search("words").count == 1)
    try database.database.execute("DROP TRIGGER stop_delete")
    #expect(try database.deleteRecords(from: base + 1_000, to: .distantFuture).moments == 1)
    #expect(try database.moments.search("words").isEmpty)
}

@Test func cleanupInBatchesKeepsTheEntryWhilePicturesAreLeft() throws {
    let database = try TempDatabase().openDatabase()
    for index in 0..<12 {
        try read("com.apple.Notes", at: -5_000 + Double(index) * 20, in: database)
    }
    let vault = try read("com.example.Vault", at: 0, until: 9_100, in: database)
    try film([1, 500], in: database)
    try film([5_000, 7_000], in: database)
    try database.deleteRecords(from: base + 9_000, to: .distantFuture)
    func cleanUp() throws -> Int { try database.deleteText(startedBefore: base + 20_000) }

    #expect(try cleanUp() == 12)
    #expect(
        try database.moments.moments(from: .distantPast, to: .distantFuture).map(\.id) == [vault]
    )
    #expect(try shared(database).isEmpty)

    try database.video.deleteSegments(endedBefore: base + 1_000)
    #expect(try cleanUp() == 0)
    #expect(try database.video.frameCount() == 2)
    #expect(try shared(database).isEmpty)

    try database.video.deleteSegments(endedBefore: base + 8_000)
    #expect(try cleanUp() == 1)
    #expect(try database.moments.count() == 0)
}

@Test(arguments: [false, true])
func theRememberedAppNamesNeverGiveAwayAnEmptiedPage(embedded: Bool) throws {
    let database = try TempDatabase().openDatabase()
    let view = database.hiding(ShareFilter())
    try read("com.apple.Notes", at: 0, until: 10, in: database)
    try read("com.example.Vault", at: 1_000, until: 3_100, in: database)
    try film([1, 1_000.5], in: database)
    if embedded {
        for pending in try database.embeddings.pendingMoments(
            model: "test",
            settledBefore: .distantFuture,
            limit: 10
        ) {
            let vector = ChunkVector(key: Data(pending.moment.id.uuidString.utf8), vector: [1, 0])
            #expect(try database.embeddings.save([vector], for: pending, model: "test"))
        }
    }
    let everything = ["com.example.Vault app", "com.apple.Notes app"]
    #expect(try database.moments.appNames(limit: 10) == everything)
    #expect(try view.moments.appNames(limit: 10) == everything)

    try database.deleteRecords(from: base + 3_000, to: .distantFuture)

    for _ in 0..<2 {
        #expect(try database.moments.appNames(limit: 10) == everything)
        #expect(try view.moments.appNames(limit: 10) == ["com.apple.Notes app"])
    }
}

@Test(arguments: [false, true])
func anEmptiedPagesWordsLeaveTheDatabaseFile(cutShort: Bool) throws {
    struct Stopped: Error {}
    let temp = try TempDatabase()
    let database = try temp.openDatabase()
    let scanner = PageScanner(key: try #require(try temp.keyStore.readKey()))
    let words = ["zqvorbextext", "zqvorbextitle", "zqvorbexhost"]
    let page = Moment(
        timestamp: base,
        appName: "Vault",
        bundleID: "com.example.Vault",
        windowTitle: words[1],
        url: "https://\(words[2]).example/key",
        text: words[0],
        source: .accessibility
    )
    try read("com.apple.Notes", at: -5_000, in: database)
    try database.moments.insert(page)
    for second in stride(from: 0.0, through: 1_100, by: 10) {
        database.moments.frontPages.saw(page.id, at: base + second)
    }
    try film([0.5, 300], in: database)
    func pages(_ word: String) throws -> Int {
        let found = try scanner.pagesContaining(word, databaseURL: temp.url)
        return found.database + found.wal
    }
    for word in words { #expect(try pages(word) > 0) }

    if cutShort {
        try database.inTransaction {
            try database.markPurgePending()
            let open = try database.findOpenPages(from: base + 1_000, to: .distantFuture)
            #expect(open.count == 1)
            _ = try database.remove(open, before: base + 1_000, keepingEntry: false)
        }
        #expect(throws: Stopped.self) {
            try database.purgeText(pages: 1, afterStep: { _ in throw Stopped() })
        }
        #expect(database.hasPendingPurge)
        #expect(try temp.openDatabase().finishPendingPurge())
    } else {
        #expect(try database.deleteRecords(from: base + 1_000, to: .distantFuture).purged)
    }

    #expect(!database.hasPendingPurge)
    #expect(try database.moments.count() == 2)
    for word in words { #expect(try pages(word) == 0) }
}

@Test(arguments: [nil, "com.example.Vault"])
func anEmptiedPageIsNotListedAsRecent(app: String?) throws {
    let database = try TempDatabase().openDatabase()
    let notes = try read("com.apple.Notes", at: 0, until: 10, in: database)
    let vault = try read("com.example.Vault", at: 1_000, until: 3_100, in: database)
    try film([1, 1_000.5], in: database)
    func recent() throws -> [UUID] {
        try database.moments.recentMoments(
            from: .distantPast,
            to: base + 4_000,
            app: app,
            before: nil,
            limit: 10
        ).map(\.moment.id)
    }
    func latest() throws -> [UUID] {
        try database.moments.latestMoments(
            from: .distantPast,
            to: base + 4_000,
            app: app,
            limit: 10
        ).map(\.id)
    }
    #expect(try recent() == (app == nil ? [vault, notes] : [vault]))
    #expect(try latest() == recent())

    try database.deleteRecords(from: base + 3_000, to: .distantFuture)

    #expect(try recent() == (app == nil ? [notes] : []))
    #expect(try latest() == recent())
    #expect(try linked(database).contains(1_000.5))
}
