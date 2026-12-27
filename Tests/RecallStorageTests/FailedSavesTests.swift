import Foundation
import RecallCore
import SQLCipher
import Testing

@testable import RecallStorage

private struct Rig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-failed-saves-\(UUID().uuidString)")
    let keys = InMemoryKeyStore()

    func open() throws -> RecallDatabase { try RecallDatabase.open(in: folder, keyStore: keys) }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func moment(_ number: Int) -> Moment {
        Moment(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(number)),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "Untitled",
            text: "note \(number) " + String(repeating: "lorem ipsum \(number) ", count: 40),
            source: .accessibility
        )
    }

    func save(_ number: Int, in database: RecallDatabase) throws {
        try database.moments.saving(if: { true }) { try database.moments.insert(moment(number)) }
    }

    func damageOldText() throws {
        let database = try open()
        for number in 0..<300 { try save(number, in: database) }
        let find = try database.database.prepare(
            """
            SELECT pageno, pgsize FROM dbstat
            WHERE name = 'text_blocks' AND pagetype = 'leaf' ORDER BY pageno LIMIT 1 OFFSET 4
            """
        )
        try #require(try find.step())
        let offset = (find.int64(at: 0) - 1) * find.int64(at: 1) + 100
        try find.reset()
        try database.database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let file = try FileHandle(
            forWritingTo: folder.appendingPathComponent(RecallDatabase.fileName)
        )
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: Data(repeating: 0xA5, count: 64))
    }

    func readEverything(in database: RecallDatabase) throws {
        try database.database.execute("SELECT sum(length(text)) FROM text_blocks")
    }
}

private actor Waits {
    private(set) var count = 0
    func add() { count += 1 }
}

@Test func aSaveThatFailsBecauseOfADamagedPageMeansNothingCanBeSaved() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try rig.damageOldText()
    let database = try rig.open()
    try rig.save(1_000, in: database)
    #expect(await !database.canNoLongerSave(wait: { _ in }))

    #expect(throws: StorageError.self) { try rig.readEverything(in: database) }
    #expect(database.failedSaves == 0)
    for number in 1_001...1_003 {
        #expect(throws: StorageError.self) { try rig.save(number, in: database) }
    }
    #expect(database.failedSaves == 3)
    #expect(database.lastFailedSave.contains("SQLite error"))
    let waits = Waits()
    #expect(await database.canNoLongerSave(wait: { _ in await waits.add() }))
    #expect(await waits.count == 1)

    let reopened = try rig.open()
    try rig.save(1_004, in: reopened)
    #expect(await !reopened.canNoLongerSave(wait: { _ in }))
}

@Test func aCheckThatIsInterruptedStopsNothing() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try rig.damageOldText()
    let database = try rig.open()
    #expect(throws: StorageError.self) { try rig.readEverything(in: database) }
    #expect(await !database.canNoLongerSave(wait: { _ in throw CancellationError() }))
}

@Test func theSecondLookDecides() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try rig.damageOldText()
    let database = try rig.open()
    #expect(throws: StorageError.self) { try rig.readEverything(in: database) }
    let file = rig.folder.appendingPathComponent(RecallDatabase.fileName)
    let waits = Waits()

    let isBroken = await database.canNoLongerSave(wait: { _ in
        await waits.add()
        try FileManager.default.removeItem(at: file)
    })

    #expect(await waits.count == 1)
    #expect(!isBroken)
}

@Test func aHistoryThatIsGoneIsLeftToItsOwnCheck() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try rig.damageOldText()
    let database = try rig.open()
    #expect(throws: StorageError.self) { try rig.readEverything(in: database) }
    try FileManager.default.removeItem(
        at: rig.folder.appendingPathComponent(RecallDatabase.fileName)
    )
    #expect(await !database.canNoLongerSave(wait: { _ in }))
}

@Test func aBusyHistoryStopsNothing() async throws {
    let rig = Rig()
    defer { rig.remove() }
    let database = try rig.open()
    let other = try rig.open()
    database.database.setBusyTimeout(milliseconds: 1)
    try other.database.execute("BEGIN IMMEDIATE")
    #expect(throws: StorageError.self) { try rig.save(1, in: database) }
    #expect(database.failedSaves == 0)
    #expect(await !database.canNoLongerSave(wait: { _ in }))
    try other.database.execute("ROLLBACK")
    try rig.save(1, in: database)
}

@Test func aFullDiskStopsNothing() async throws {
    let rig = Rig()
    defer { rig.remove() }
    let database = try rig.open()
    try database.database.execute("PRAGMA max_page_count = 1")
    #expect(throws: StorageError.self) {
        for number in 0..<500 { try rig.save(number, in: database) }
    }
    #expect(database.failedSaves == 0)
    #expect(await !database.canNoLongerSave(wait: { _ in }))
}

@Test func aConnectionThatMayNotWriteButStillReadsStopsNothing() async throws {
    let rig = Rig()
    defer { rig.remove() }
    let database = try rig.open()
    try database.database.execute("PRAGMA query_only = ON")
    #expect(throws: StorageError.self) { try rig.save(1, in: database) }
    #expect(database.failedSaves == 1)
    let waits = Waits()
    #expect(await !database.canNoLongerSave(wait: { _ in await waits.add() }))
    #expect(await waits.count == 0)
}

@Test func theCheckLeavesAHealthyHistoryAsItIs() async throws {
    let rig = Rig()
    defer { rig.remove() }
    let database = try rig.open()
    for number in 0..<5 {
        #expect(await !database.canNoLongerSave(wait: { _ in }))
        try rig.save(number, in: database)
    }
    #expect(try database.moments.count() == 5)
    #expect(database.failedSaves == 0)
}
