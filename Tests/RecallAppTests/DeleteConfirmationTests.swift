import AppKit
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

@MainActor @Test func deletingRequiresAnExplicitConfirmationForTheSelectedDuration() {
    for response in [
        NSApplication.ModalResponse.alertFirstButtonReturn, .alertThirdButtonReturn, .abort, .stop,
    ] {
        let confirmed = DeleteDialogs.confirm(minutes: 5, isCurrent: { true }) { _ in response }
        #expect(!confirmed)
    }
    var asked: [Int] = []
    let confirmed = DeleteDialogs.confirm(minutes: 15, isCurrent: { true }) { minutes in
        asked.append(minutes)
        return .alertSecondButtonReturn
    }
    #expect(confirmed)
    #expect(asked == [15])
}

@MainActor @Test func anUnavailableSessionNeverPromptsForDeletion() {
    var asked = false
    let confirmed = DeleteDialogs.confirm(minutes: 5, isCurrent: { false }) { _ in
        asked = true
        return .alertSecondButtonReturn
    }
    #expect(!asked)
    #expect(!confirmed)
}

@MainActor @Test func aSessionEndingDuringConfirmationCancelsDeletion() {
    var available = true
    let confirmed = DeleteDialogs.confirm(minutes: 5, isCurrent: { available }) { _ in
        available = false
        return .alertSecondButtonReturn
    }
    #expect(!confirmed)
}

@MainActor @Test func replacingTheDatabaseDuringConfirmationCancelsDeletion() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent(RecallDatabase.fileName)
    try Data([1]).write(to: file)
    let watch = try #require(DatabaseFileWatch(dataDirectory: folder))
    let confirmed = DeleteDialogs.confirm(minutes: 5, isCurrent: watch.isStillThere) { _ in
        do {
            try Data([2]).write(to: file, options: .atomic)
        } catch {
            Issue.record(error)
        }
        return .alertSecondButtonReturn
    }
    #expect(!watch.isStillThere())
    #expect(!confirmed)
    #expect(try Data(contentsOf: file) == Data([2]))
}

@MainActor @Test func aFailedPauseIsNotReportedAsAFailedDeletion() {
    let message = DeleteDialogs.controlProblemMessage(CocoaError(.fileWriteOutOfSpace))
    let text = DeleteDialogs.controlProblemTitle + message
    #expect(text.contains("could not save that change"))
    #expect(text.contains("out of storage space"))
    #expect(text.contains("whether Recall is recording"))
    #expect(!text.localizedCaseInsensitiveContains("delete"))
}

@MainActor @Test func theDeleteQuestionNamesTheTimeChosenInTheMenu() {
    let titles = MenuModel.deleteChoices.map {
        DeleteDialogs.confirmationAlert(minutes: $0).messageText
    }
    #expect(
        titles == [
            "Delete the last 5 minutes?", "Delete the last 15 minutes?", "Delete the last hour?",
            "Delete the last 24 hours?",
        ]
    )
    let alert = DeleteDialogs.confirmationAlert(minutes: 60)
    #expect(alert.buttons.map(\.title) == ["Cancel", "Delete"])
    #expect(
        alert.buttons.map(\.hasDestructiveAction) == [false, NSButton.showsDestructiveInRed]
    )
    #expect(alert.informativeText.contains("in the last hour."))
}

@MainActor @Test(arguments: MenuModel.deleteChoices)
func theDeleteQuestionSaysOlderPartsGoAndOlderPagesStay(minutes: Int) throws {
    let text = DeleteDialogs.confirmationAlert(minutes: minutes).informativeText
    let parts = try #require(text.range(of: "Of a long chat or Terminal window, older parts"))
    let unknown = try #require(text.range(of: "can’t tell whether a page was open, it keeps it"))
    let older = try #require(text.range(of: "Older pages can still show some of the same text"))
    #expect(parts.upperBound < unknown.lowerBound && unknown.upperBound < older.lowerBound)
    #expect(text.contains("older parts can go too, even if they were saved long before."))
    #expect(text.contains("To delete those too, "))
    #expect(text.contains("It also deletes everything newer."))
}

@MainActor @Test func theDeleteQuestionOffersALongerTimeOnlyWhereTheMenuHasOne() throws {
    let longest = try #require(MenuModel.deleteChoices.max())
    for minutes in MenuModel.deleteChoices {
        let text = DeleteDialogs.confirmationAlert(minutes: minutes).informativeText
        #expect(text.contains("choose a longer time.") == (minutes != longest))
        #expect(text.contains("use the recall delete command") == (minutes == longest))
        #expect(
            text.contains("“The recall command in a downloaded copy”") == (minutes == longest)
        )
    }
}

@MainActor @Test(arguments: MenuModel.deleteChoices)
func theDeleteQuestionSaysOlderDatabaseCopiesGoToo(minutes: Int) throws {
    let alert = DeleteDialogs.confirmationAlert(minutes: minutes)
    let text = alert.informativeText
    let note = try #require(text.range(of: RecentDeleter.olderCopiesNote))
    let end = try #require(text.range(of: "This cannot be undone."))
    #expect(note.upperBound < end.lowerBound)
    #expect(text.contains("copies of your history it made on this Mac before an upgrade"))
    #expect(alert.buttons.map(\.title) == ["Cancel", "Delete"])
}

@MainActor private final class Answers {
    var takes: [Bool] = []
}

@MainActor @Test func onlyACleanDeletionTakesTheKeyboard() async {
    let place = AskedWindow.Place(app: .current, windows: [])
    func takesKeyboard(_ report: DeletionReport) async -> [Bool] {
        let answers = Answers()
        await DeleteDialogs.showResult(report, askedFrom: place) { asked, takes, _ in
            #expect(asked.app == place.app)
            answers.takes.append(takes)
        }
        return answers.takes
    }
    let clean = DeletionReport(records: DeletedRecords(moments: 3, purged: true))
    var leftFile = clean
    leftFile.fileErrors = ["a file"]
    var leftCopy = clean
    leftCopy.records.backupErrors = ["a copy"]
    let unfinished = DeletionReport(records: DeletedRecords(moments: 3, purged: false))
    var staysInBackup = clean
    staysInBackup.records.backupCannotBeReached = true
    #expect(await takesKeyboard(clean) == [true])
    #expect(await takesKeyboard(unfinished) == [false])
    #expect(await takesKeyboard(leftFile) == [false])
    #expect(await takesKeyboard(leftCopy) == [false])
    var onDrive = clean
    onDrive.driveCopiesStay = true
    #expect(await takesKeyboard(onDrive) == [false])
    #expect(onDrive.summary.contains("Google Drive may still have copies"))
    #expect(await takesKeyboard(staysInBackup) == [false])
}
