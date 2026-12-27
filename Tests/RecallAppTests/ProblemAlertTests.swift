import AppKit
import RecallCore
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallKit

@Test func problemsReadPlainlyWithoutTheTechnicalText() {
    struct Odd: Error {}
    let errors: [any Error] = [
        CocoaError(.fileWriteOutOfSpace), CocoaError(.fileWriteNoPermission),
        CocoaError(.fileReadCorruptFile), POSIXError(.ENOSPC), POSIXError(.EACCES),
        RecordingControlError(path: "/made/up/control.json", reason: "Error Domain=Made Code=1"),
        ConfigFileError(path: "/made/up/config.json", reason: "Error Domain=Made Code=2"),
        UserSettingsError.notJSON, StorageError.sqlite(code: 5, message: "database is locked"),
        StorageError.keyLockFailed(path: "/made/up/lock", errno: EACCES), Odd(),
    ]
    for error in errors {
        let advice = ProblemAlert.advice(for: error)
        #expect(!advice.isEmpty)
        for raw in ["Domain", "Code=", "Odd", "/made/up", "Optional", "database is locked"] {
            #expect(!advice.contains(raw), "\(advice)")
        }
    }
    #expect(ProblemAlert.advice(for: POSIXError(.ENOSPC)).contains("out of storage space"))
    #expect(ProblemAlert.advice(for: CocoaError(.fileWriteNoPermission)).contains("permissions"))
    let full = StorageError.sqlite(code: 13, message: "database or disk is full")
    #expect(ProblemAlert.advice(for: full).contains("out of storage space"))
    let locked = StorageError.keyLockFailed(path: "/made/up/lock", errno: EACCES)
    #expect(ProblemAlert.advice(for: locked).contains("permissions"))
    let unsafe = ConfigFile.BrowserAudio.Failure.unsafeFile
    #expect(ProblemAlert.advice(for: unsafe).contains("config.json"))
    #expect(ProblemAlert.advice(for: unsafe).contains("Don’t delete it"))
    let control = RecordingControlError(path: "/made/up/control.json", reason: "bad")
    #expect(ProblemAlert.advice(for: control).contains("control.json"))
    #expect(ProblemAlert.advice(for: control).contains("Don’t delete it"))
}

@MainActor
@Test(arguments: [
    "Another Recall process is changing it. Try again.",
    "keyLockFailed(path: \"/made/up/control.json.lock\", errno: 13)",
])
func aSwitchChangeThatWasNotSavedGetsNoRepairSteps(reason: String) throws {
    let error = RecordingControlError(
        path: "/made/up/control.json",
        reason: reason,
        isUnsavedChange: true
    )
    let advice = ProblemAlert.advice(for: error)
    #expect(advice.contains("couldn’t save that change"))
    #expect(advice.contains("Try again"))
    #expect(
        advice.contains(
            "Unless it says “Pause Not Saved”, “Choice Not Saved…”, “Settings Missing…” or “Settings File Missing…”, quit Recall"
        )
    )
    #expect(UnsavedPause.notice.hasPrefix("Pause Not Saved"))
    #expect(!advice.contains("process"))
    #expect(!advice.contains("/made/up"))
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("recall-test-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    ProblemAlert.show("Title", message: advice, details: "\(error)", pasteboard: pasteboard) { _ in
        .alertSecondButtonReturn
    }
    let copied = try #require(pasteboard.string(forType: .string))
    #expect(copied.contains(reason))
    for repair in ["control.json in its", "visualRecordEnabled", "ordinary file", "elete it"] {
        #expect(!advice.contains(repair))
        #expect(!copied.contains(repair))
    }
}

@MainActor @Test func copiedDetailsSayNotToDeleteEitherSettingsFile() throws {
    let errors: [any Error] = [
        ConfigFileError(path: "/made/up/config.json", reason: "bad"),
        ConfigFileError(path: "/made/up/config.json", reason: "bad", isSettingsProblem: true),
        RecordingControlError(path: "/made/up/control.json", reason: "bad"),
    ]
    for error in errors {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("recall-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        ProblemAlert.show(
            "Title",
            message: ProblemAlert.advice(for: error),
            details: "\(error)",
            pasteboard: pasteboard
        ) { _ in .alertSecondButtonReturn }
        let copied = try #require(pasteboard.string(forType: .string))
        #expect(copied.contains("Don’t delete it"))
        #expect("\(error)".contains("Do not delete it"), "\(error)")
        #expect(copied.contains("\(error)"))
    }
}

@MainActor @Test func technicalDetailsAreCopiedOnlyWhenAsked() {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("recall-test-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString("before", forType: .string)
    func show(_ response: NSApplication.ModalResponse) {
        ProblemAlert.show(
            "Title",
            message: "Plain words",
            details: "Code=640",
            pasteboard: pasteboard
        ) { alert in
            #expect(alert.buttons.map(\.title) == ["OK", "Copy Details"])
            #expect(!alert.informativeText.contains("Code=640"))
            return response
        }
    }
    show(.alertFirstButtonReturn)
    #expect(pasteboard.string(forType: .string) == "before")
    show(.alertSecondButtonReturn)
    #expect(pasteboard.string(forType: .string) == "Title\n\nPlain words\n\nCode=640")
}

@MainActor @Test func aPartlyFailedDeletionKeepsItsErrorsForTheDetails() {
    var records = DeletedRecords()
    records.backupErrors = ["Could not delete a database copy (old): Code=1"]
    var report = DeletionReport(records: records)
    report.fileErrors = ["clip.wav: Code=2"]
    let message = DeleteDialogs.problemMessage(report)
    #expect(!message.contains("Code="))
    #expect(message.contains("A backup may still hold what you deleted."))
    #expect(message.contains("Some files could not be removed."))
    #expect(message.contains("Recall usually tries again by itself."))
    #expect(message.contains("See “Delete recent history” in Recall’s README"))
    #expect(!message.contains("Google Drive"))
    #expect(report.errorDetails == records.backupErrors + report.fileErrors)
    #expect(report.summary.contains("Code=1"))
    #expect(!message.contains("so it was kept"))
    report.records.mayHaveKeptOpenPage = true
    #expect(DeleteDialogs.problemMessage(report).contains("so it was kept"))
}

@Test func aBrokenSettingsFileIsNamedWithItsReason() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("not json".utf8).write(to: ConfigFile.url(in: folder))
    func advice(_ change: () throws -> Void) -> String {
        do {
            try change()
            return ""
        } catch {
            return ProblemAlert.advice(for: error)
        }
    }
    let answers = [
        advice { try ConfigFile.setAppHide("test.app", duration: .always, dataDirectory: folder) },
        advice { try ConfigFile.setServerEnabled(true, dataDirectory: folder) },
    ]
    for answer in answers {
        #expect(answer.contains("config.json"))
        #expect(answer.contains("It is not valid JSON."))
        #expect(answer.contains("Don’t delete it"))
    }
}

@MainActor @Test func aFailedDriveRemovalIsSaidPlainly() {
    var drive = DeletionReport(records: DeletedRecords(purged: true))
    drive.fileErrors = ["copies on Google Drive: Code=3"]
    drive.driveCopiesMayRemain = true
    let onlyDrive = DeleteDialogs.problemMessage(drive)
    #expect(drive.hasFailures)
    #expect(onlyDrive.contains("Google Drive"))
    #expect(onlyDrive.contains("may still be there"))
    #expect(!onlyDrive.contains("Some files could not be removed."))
    #expect(!onlyDrive.contains("tries again by itself"))
    drive.fileErrors.append("clip.wav: Code=4")
    let both = DeleteDialogs.problemMessage(drive)
    #expect(both.contains("Some files could not be removed."))
    #expect(both.contains("may still be there"))
    #expect(!both.contains("Code="))
}
