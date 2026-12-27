import Foundation
import RecallKit
import RecallStorage
import Testing

@testable import RecallCLI

@Test func theDeletePreviewSaysOlderCopiesGoToo() {
    #expect(
        DeleteCommand.preview(minutes: 15) == """
            This deletes everything Recall saved in the last 15 minutes, including pins.
            A page already open when that time began is kept, unless it changed since then.
            If it changed, its older pins and very similar pages from just before go too.
            While Recall is running, Delete Recent in its menu can remove that page too.
            Older pages can still show some of the same text. To delete those too, use a longer \
            --last. It also deletes everything newer.
            Recall also deletes any copies of your history it made on this Mac before an upgrade, \
            no matter how old they are.
            It cannot be undone. Run again with --yes to delete.
            """
    )
}

@Test func theDeletePreviewOffersALongerTimeOnlyWhereThereIsOne() throws {
    let longest = try #require(RecentDuration.minutes(from: "7d"))
    for minutes in [1, 60, RecentDuration.minutesPerDay, longest - 1] {
        #expect(DeleteCommand.preview(minutes: minutes).contains("use a longer --last."))
    }
    let text = DeleteCommand.preview(minutes: longest)
    #expect(text.contains("the last 7 days, including pins."))
    #expect(text.contains("Older pages can still show some of the same text.\n"))
    #expect(!text.contains("longer --last"))
}

@Test func theDeletePreviewNamesTheMenuOnlyAsFarAsItReaches() {
    let line = "While Recall is running, Delete Recent in its menu can remove that page too.\n"
    for minutes in [1, 60, RecentDuration.minutesPerDay] {
        #expect(DeleteCommand.preview(minutes: minutes).contains("go too.\n\(line)Older pages"))
    }
    for minutes in [RecentDuration.minutesPerDay + 1, 7 * RecentDuration.minutesPerDay] {
        let text = DeleteCommand.preview(minutes: minutes)
        #expect(!text.contains("Delete Recent"))
        #expect(text.contains("go too.\nOlder pages"))
    }
}

@Test func deletingFromAnEmptiedHistoryLeavesItsLastCopies() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-delete-emptied-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let keys = InMemoryKeyStore()
    let file = folder.appendingPathComponent(RecallDatabase.fileName)
    let copy = folder.appendingPathComponent("recall.db-backup-20270115-080000")
    _ = try RecallDatabase.open(in: folder, keyStore: keys)
    #expect(try DeleteCommand.open(in: folder, keyStore: keys) != nil)
    try Data("the last good history".utf8).write(to: copy)
    try FileHandle(forWritingTo: file).truncate(atOffset: 0)

    #expect(throws: StorageError.historyMissing(path: file.path)) {
        try DeleteCommand.open(in: folder, keyStore: keys)
    }

    #expect(try Data(contentsOf: file).isEmpty)
    #expect(FileManager.default.fileExists(atPath: copy.path))
}
