import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallApp

@MainActor
@Test func aTypedWebsiteIsCheckedBeforeItIsAdded() {
    func answer(_ text: String, _ entries: [ExclusionEntry] = []) -> (
        entry: ExclusionEntry?, problem: String?
    ) { NeverRecordedSection.answer(to: text, among: entries) }
    for text in ["example.com", " https://Example.com/page?q=1 ", "*.example.com", "example.com."] {
        #expect(answer(text).entry == .site("example.com"), "\(text)")
        #expect(answer(text).problem == nil)
    }
    for text in ["", "   ", "example", "two words.com", "..", "https://"] {
        #expect(answer(text).entry == nil && answer(text).problem != nil, "\(text)")
    }
    #expect(answer("www.chase.com").problem == "Recall already leaves out www.chase.com.")
    let taken = answer("Example.com", [.site("https://example.com/")])
    #expect(taken.entry == nil && taken.problem == "example.com is already in the list.")
}

@MainActor
@Test func thePageShowsWhatIsInTheFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = SettingsModel(dataDirectory: folder, usage: { nil }, handle: { _ in })
    model.section = .neverRecorded
    model.refresh()
    #expect(model.neverRecorded == [])
    let file = ConfigFile.url(in: folder)
    try Data(
        #"{"excludedBundleIDs": ["com.example.A", "odd one"], "excludedHosts": ["a.example"]}"#.utf8
    )
    .write(to: file)
    model.refresh()
    #expect(
        model.neverRecorded == [.app("com.example.A"), .app("odd one"), .site("a.example")]
    )
    #expect(model.neverRecorded?.map(\.isUnderstood) == [true, false, true])
    try Data("{broken".utf8).write(to: file)
    model.refresh()
    #expect(model.neverRecorded == nil)
}

@MainActor
@Test func aChosenAppThatIsAlreadyLeftOutChangesNothing() {
    let new = FrontApp(name: "New", bundleID: "com.example.New")
    let vault = FrontApp(name: "Vault", bundleID: "com.apple.Passwords")
    #expect(NeverRecordedSection.choice((new, nil), among: []).app == new)
    let taken = NeverRecordedSection.choice((new, nil), among: [.app("COM.example.new")])
    #expect(taken.app == nil && taken.problem == "New is already in the list.")
    let own = NeverRecordedSection.choice((vault, nil), among: [])
    #expect(own.app == nil && own.problem == "Recall already leaves out Vault.")
    #expect(NeverRecordedSection.choice((nil, "No"), among: []).problem == "No")
}

@MainActor
@Test func theMessageOnlySaysTheScreenStoppedWhileItIsHeld() {
    let held = AppDelegate.restartProblem(isHeld: true)
    let video = AppDelegate.restartProblem(isHeld: false)
    #expect(held.contains("isn’t recording your screen now"))
    #expect(!video.contains("isn’t recording your screen now") && video.contains("in use"))
    for isRunning in [true, false] {
        let damaged = NeverRecordedSection.unreadable(
            isMissing: false,
            isRunning: isRunning,
            state: MenuState()
        )
        #expect(!damaged.contains("missing"))
    }
}

@MainActor
@Test func aStoppedRecallDoesNotSayThatTheSettingsStillCount() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-never-stopped-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = SettingsModel(dataDirectory: folder, usage: { nil }, handle: { _ in })
    #expect(NeverRecordedSection.unreadable(model) == LostSettings.advice)
    model.state.openFailure = ConfigFileError.lost
    #expect(NeverRecordedSection.unreadable(model) == LostSettings.message)
    model.state.markDatabaseLost()
    #expect(NeverRecordedSection.unreadable(model) == MenuState.databaseChanged)
    #expect(!LostSettings.message.contains("still count"))
    model.exclusionsInUse = { .defaults }
    #expect(NeverRecordedSection.unreadable(model) == NeverRecordedSection.missing)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
    #expect(NeverRecordedSection.unreadable(model) == "Check config.json in the data folder.")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
}

@MainActor
@Test func aHelperOfAListedAppCanBeAddedAndRemoved() {
    let helper = FrontApp(name: "Helper", bundleID: "com.apple.Passwords.MenuBarExtra")
    let entry = ExclusionEntry.app(helper.bundleID)
    #expect(NeverRecordedSection.choice((helper, nil), among: []).app == helper)
    #expect(entry.removalNote(among: [entry]).contains("still leaves out its text and video"))
    #expect(entry.note(inUse: .defaults)?.contains("config.json") == true)
    let own = ExclusionEntry.app("com.example.Vault.helper")
    #expect(own.removalNote(among: [own]).contains("From now on"))
}

@Test func removingSaysWhenRecallsOwnListStillLeavesItOut() {
    #expect(ExclusionEntry.site("chase.com").removalNote().contains("still leaves it out"))
    #expect(ExclusionEntry.site("a.example").removalNote().contains("From now on"))
}

@MainActor
@Test func thePageSaysWhatAnEntryReallyDoes() {
    let parent = ExclusionEntry.site("example.com")
    let child = ExclusionEntry.site("a.example.com")
    #expect(child.removalNote(among: [parent, child]).contains("Another entry"))
    #expect(parent.removalNote(among: [parent, child]).contains("From now on"))
    #expect(
        ExclusionEntry.site("localhost").isUnderstood && ExclusionEntry.site("com").isUnderstood
    )
    #expect(!ExclusionEntry.app("Slack").isUnderstood)
    var list = ExclusionList.defaults
    #expect(child.note(inUse: nil) == nil)
    #expect(child.note(inUse: list)?.contains("config.json") == true)
    list.hosts.append("example.com")
    #expect(child.note(inUse: list) == nil)
    let answer = NeverRecordedSection.answer(to: "www.example.com", among: [])
    #expect(answer.entry == .site("www.example.com"))
    #expect(answer.problem?.contains("For all of example.com") == true)
    #expect(NeverRecordedSection.answer(to: "www.com", among: []).problem == nil)
    #expect(NeverRecordedSection.unique([child, parent, child]) == [child, parent])
}
