import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

@Test func theMenuSaysThatTheSettingsFileIsMissing() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-lost-settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: ConfigFile.url(in: folder))
    try SettingsFileMark.keep(in: folder)
    try FileManager.default.removeItem(at: ConfigFile.url(in: folder))
    let error = #expect(throws: ConfigFileError.self) {
        try ConfigFile.load(dataDirectory: folder)
    }
    var state = MenuState()
    state.openFailure = "\(try #require(error))"
    #expect(state.settingsAreLost)
    #expect(state.menuStatus == "Not Recording • Settings Missing")
    #expect(state.menuWarning?.title == "Settings Missing…")
    #expect(state.historyUnavailable == LostSettings.message)
    for text in [LostSettings.message, NeverRecordedSection.missing] {
        #expect(text.contains("An older copy may miss your latest choices"))
        #expect(text.contains("AI apps follow it at once"))
        #expect(text.contains("choose Always for it"))
    }
    #expect(NeverRecordedSection.missing.contains("any apps and websites you excluded"))
    #expect(LostSettings.advice.contains("Look in the Recall menu before you put it back"))
    #expect(SavingStop.settingsFirst.contains("choose “Settings File Missing…”"))
    #expect(
        LostSettings.confirmMessage.hasSuffix("except in browsers you added to that file yourself.")
    )
    #expect(state.plainError(state.openFailure ?? "").contains("is missing"))
    state.openFailure = nil
    state.settingsWentMissing = true
    #expect(state.menuWarning?.title == "Settings File Missing…")
    state.openFailure = "Cannot use config.json: It has a mistake."
    #expect(!state.settingsAreLost && state.menuWarning?.title == "Retry")
}

@MainActor @Test func openNotesStayOpenWhileTheSettingsFileIsMissing() throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let context = fixture.context
    let file = ConfigFile.url(in: context.dataDirectory)
    func write(_ text: String) throws { try Data(text.utf8).write(to: file) }
    try write("{}")
    let allows = try #require(TimelineLocalScreen.notesAccess(to: context, reopening: false))
    #expect(allows())
    try FileManager.default.removeItem(at: file)
    #expect(allows())
    for halfCopied in ["", "{"] {
        try write(halfCopied)
        #expect(allows())
    }
    try write("{}")
    #expect(allows())
    try write("{")
    #expect(!allows())
    try write(#"{"claudeHiddenBundleIDs": ["com.example.Vault"]}"#)
    #expect(!allows())
}

@MainActor @Test func heldNotesReopenWhileTheSettingsFileIsMissingButNewOnesDoNot() throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let context = fixture.context
    let file = ConfigFile.url(in: context.dataDirectory)
    func write(_ text: String) throws { try Data(text.utf8).write(to: file) }
    try write("{}")
    _ = try TimelineLocalScreen.hidden(in: context)
    try FileManager.default.removeItem(at: file)
    #expect(TimelineLocalScreen.notesAccess(to: context, reopening: false) == nil)
    let allows = try #require(TimelineLocalScreen.notesAccess(to: context, reopening: true))
    #expect(allows())
    for halfCopied in ["", "{"] {
        try write(halfCopied)
        #expect(allows())
    }
    try write(#"{"claudeHiddenBundleIDs": ["com.example.Vault"]}"#)
    #expect(allows())
    try write("{}")
    #expect(!allows())
    try write("{")
    #expect(TimelineLocalScreen.notesAccess(to: context, reopening: true) == nil)
}

@MainActor private struct QuotedCall {
    let fixture: PanelSearchFixture
    let board = NSPasteboard(name: .init("recall-lost-notes-\(UUID().uuidString)"))
    var file: URL { ConfigFile.url(in: fixture.context.dataDirectory) }

    init() throws {
        fixture = try PanelSearchFixture()
        try fixture.context.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: fixture.start.addingTimeInterval(4),
                endedAt: fixture.start.addingTimeInterval(5),
                text: "I'll ask about the price."
            )
        )
        try fixture.screen(4.5, app: "Vault")
        try write("{}")
    }

    func write(_ text: String) throws { try Data(text.utf8).write(to: file) }

    func page() throws -> MeetingNotesModel {
        MeetingNotesModel(
            context: fixture.context,
            range: try #require(
                MeetingNotesRange(
                    start: fixture.start,
                    end: fixture.start.addingTimeInterval(20)
                )
            ),
            app: .webex,
            board: board,
            canAccess: { true }
        )
    }

    func load(_ model: MeetingNotesModel) async throws {
        model.refresh()
        while model.loading { try await Task.sleep(for: .milliseconds(10)) }
    }

    func held(typing notes: String?) async throws -> HeldMeetingNotes {
        let first = try page()
        defer { first.clear() }
        try await load(first)
        let quoted = try #require(first.draft.sections[.todos]?.first)
        first.set("Ask Ada for the price", for: quoted.id, in: .todos)
        if let notes { first.editNotes(notes) }
        return try #require(first.held())
    }

    func clean() {
        board.releaseGlobally()
        fixture.clean()
    }
}

@MainActor @Test func aCopyWithoutQuotesSaysSoAndTheChangedLineComesBackWithTheFile()
    async throws
{
    let call = try QuotedCall()
    defer { call.clean() }
    let held = try await call.held(typing: "Ninety held.")
    try FileManager.default.removeItem(at: call.file)
    let back = try call.page()
    defer { back.clear() }
    back.restore(held)
    try await call.load(back)
    #expect(back.copy(notes: true))
    #expect(back.waitsForQuotes && back.hasUncopiedEdits)
    #expect(back.feedback == MeetingNotesModel.copiedWithoutQuotesNote)
    let text = try #require(call.board.string(forType: .string))
    #expect(text.contains("Ninety held.") && !text.contains("price"))
    back.editNotes("Ninety held, two spare.")
    #expect(back.feedback.isEmpty)
    try call.write("{}")
    try await call.load(back)
    #expect(back.copy(notes: true) && !back.waitsForQuotes)
    #expect(call.board.string(forType: .string)?.contains("Ask Ada for the price") == true)
}

@MainActor @Test func aChangedQuoteAloneIsNotCopiedButKept() async throws {
    let call = try QuotedCall()
    defer { call.clean() }
    let held = try await call.held(typing: nil)
    try FileManager.default.removeItem(at: call.file)
    let back = try call.page()
    defer { back.clear() }
    back.restore(held)
    try await call.load(back)
    #expect(!back.copy(notes: true))
    #expect(back.feedback == MeetingNotesModel.onlyQuotesNote && back.hasUncopiedEdits)
}

@MainActor @Test func aQuoteHiddenByTheReturningFileStaysOut() async throws {
    let call = try QuotedCall()
    defer { call.clean() }
    let held = try await call.held(typing: "Ninety held.")
    try FileManager.default.removeItem(at: call.file)
    let back = try call.page()
    defer { back.clear() }
    back.restore(held)
    try await call.load(back)
    try call.write(#"{"claudeHiddenBundleIDs": ["test.Vault"]}"#)
    try await call.load(back)
    #expect(back.copy(notes: true))
    let text = try #require(call.board.string(forType: .string))
    #expect(text.contains("Ninety held.") && !text.contains("price"))
}
