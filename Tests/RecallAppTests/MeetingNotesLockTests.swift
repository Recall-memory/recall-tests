import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

@MainActor
private final class LockSession: SystemStateSource {
    var probed = SessionProbe.unlocked
    private var deliver: (SystemEvent, SleepAcknowledgement?) -> Void = { _, _ in }

    func start(deliver: @escaping @MainActor (SystemEvent, SleepAcknowledgement?) -> Void) {
        self.deliver = deliver
    }

    func stop() {}
    func probe() -> SessionProbe { probed }
    func send(_ event: SystemEvent) { deliver(event, nil) }
}

private final class NoLockStore: LockCheckStore {
    func read() -> LockCheckCalibration? { nil }
    func write(_ calibration: LockCheckCalibration?) {}
}

@MainActor
private func insertCall(into fixture: PanelSearchFixture) throws {
    for (second, stream, text) in [
        (2, AudioStream.system, "I'll ask about the price."),
        (4, .mic, "Agreed, we order the ninety."),
        (6, .system, "Who brings the hose?"),
    ] {
        try fixture.context.database.transcripts.insert(
            TranscriptRecord(
                stream: stream,
                startedAt: fixture.start.addingTimeInterval(Double(second)),
                endedAt: fixture.start.addingTimeInterval(Double(second) + 1),
                text: text
            )
        )
    }
}

enum MeetingNotesAway: String, CaseIterable, Sendable {
    case lock, screenOff, sleep, otherUser, screensaver
}

@MainActor
private final class LockStage {
    let fixture: PanelSearchFixture
    let board = NSPasteboard(name: .init("recall-lock-tests-\(UUID().uuidString)"))
    let session = LockSession()
    let gate = AwayGate()
    let coordinator: LifecycleCoordinator
    let notes: MeetingNotesWindow
    var asleep = false
    let control: RecordingControl

    init(settle: Duration = .milliseconds(200)) async throws {
        KeptMainLoop.keep()
        while !KeptMainLoop.isKept { try await Task.sleep(for: .milliseconds(5)) }
        _ = NSApplication.shared
        fixture = try PanelSearchFixture()
        try insertCall(into: fixture)
        control = RecordingControl(dataDirectory: fixture.context.dataDirectory)
        coordinator = LifecycleCoordinator(
            gate: gate,
            control: control,
            lockCheckStore: NoLockStore(),
            builds: MacOSBuild()
        )
        notes = MeetingNotesWindow(
            board: board,
            present: { $0.orderBack(nil) },
            reappear: { $0.orderBack(nil) },
            settle: settle
        )
        notes.deleteRequest = { [control] in try control.read().discardBuffersRequestedAt }
        coordinator.onChange = { [unowned self] status in
            asleep = status.asleep
            if status.asleep || gate.isAway || gate.stopsAudio {
                notes.closeWhileAway()
            }
            reopen()
        }
        coordinator.attach(session)
    }

    var isAway: Bool { asleep || gate.isAway || gate.stopsAudio || !coordinator.confirmedSession }

    private func access(reopening: Bool = false) throws -> @MainActor () -> Bool {
        let allows = try #require(
            TimelineLocalScreen.notesAccess(to: fixture.context, reopening: reopening)
        )
        return { [unowned self] in !isAway && allows() }
    }

    func reopen(atOnce: Bool = false) {
        guard TimelineLocalScreen.notesAccess(to: fixture.context, reopening: true) != nil,
            let access = try? access(reopening: true)
        else { return }
        notes.reopen(
            context: fixture.context,
            atOnce: atOnce,
            isAway: { [unowned self] in isAway },
            canAccess: access
        )
    }

    func askToDelete() throws {
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        try control.update { $0.discardBuffersRequestedAt = asked }
    }

    func open() async throws -> MeetingNotesModel {
        notes.show(
            context: fixture.context,
            start: fixture.start,
            end: fixture.start.addingTimeInterval(20),
            noticed: nil,
            app: .webex,
            microphoneOnly: false,
            soundLost: false,
            soundCameLate: false,
            isIncomplete: { false },
            isAway: { [unowned self] in isAway },
            canAccess: try access()
        )
        return try await page()
    }

    func page() async throws -> MeetingNotesModel {
        try await wait("the page to open") { notes.window != nil }
        let model = try #require(notes.model)
        try await wait("the transcript to load") { !model.loading }
        return model
    }

    func edit(_ model: MeetingNotesModel) throws {
        model.draft.title = "Lantern review"
        model.editNotes("Ninety held.")
        model.toggle(try #require(model.draft.sections[.todos]?.first).id, in: .todos)
        let question = try #require(model.draft.sections[.questions]?.first)
        model.set("Ask about the hose", for: question.id, in: .questions)
        model.set("Bring the table", for: model.add(to: .todos), in: .todos)
    }

    func leave(_ away: MeetingNotesAway) {
        switch away {
        case .lock:
            session.probed.screenLocked = true
            session.send(.lock)
        case .screenOff:
            session.probed.displayAsleep = true
            session.send(.displaySleep)
        case .sleep: session.send(.sleep)
        case .otherUser:
            session.probed.onConsole = false
            session.send(.sessionResign)
        case .screensaver: session.send(.screensaverStart)
        }
    }

    func comeBack(from away: MeetingNotesAway) {
        session.probed = .unlocked
        switch away {
        case .lock: session.send(.unlock)
        case .screenOff: session.send(.displayWake)
        case .sleep:
            session.send(.wake)
            session.send(.displayWake)
        case .otherUser: session.send(.sessionActive)
        case .screensaver: session.send(.screensaverStop)
        }
    }

    func hide(_ bundleID: String) throws {
        try Data(#"{"claudeHiddenBundleIDs":["\#(bundleID)"]}"#.utf8)
            .write(to: ConfigFile.url(in: fixture.context.dataDirectory), options: .atomic)
    }

    func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<2_400 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Timed out waiting: \(what)")
        throw CancellationError()
    }

    func clean() {
        coordinator.onChange = { _ in }
        coordinator.detach()
        notes.forget()
        board.releaseGlobally()
        fixture.clean()
    }
}

private let isVirtualMac: Bool = {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
}()

@MainActor
@Suite(
    .serialized,
    .timeLimit(.minutes(5)),
    .enabled(if: isVirtualMac, "These tests open windows, so they run only in a virtual Mac")
)
struct MeetingNotesLockTests {
    @Test func typedNotesComeBackAndAreAskedAboutWhileTheSettingsFileIsMissing() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let settings = ConfigFile.url(in: stage.fixture.context.dataDirectory)
        try Data("{}".utf8).write(to: settings)
        try stage.edit(try await stage.open())
        try FileManager.default.removeItem(at: settings)
        stage.leave(.lock)
        try await stage.wait("the page to close") { stage.notes.window == nil }
        stage.comeBack(from: .lock)
        let model = try await stage.page()
        #expect(model.draft.title == "Lantern review" && model.draft.notes == "Ninety held.")
        var quit = false
        stage.notes.askBeforeDiscarding(.quitting) { quit = true }
        let question = try #require(stage.notes.question)
        try await stage.wait("the question to appear") {
            stage.notes.window?.attachedSheet === question.window
        }
        question.buttons[0].performClick(nil)
        try await stage.wait("the question to close") { stage.notes.question == nil }
        #expect(stage.board.string(forType: .string)?.contains("Ninety held.") == true)
        #expect(!quit && stage.notes.window != nil && stage.notes.holdsUncopiedEdits)
        #expect(model.feedback == MeetingNotesModel.copiedWithoutQuotesNote)
    }

    @Test(arguments: MeetingNotesAway.allCases)
    func editsComeBackAfterBeingAway(_ away: MeetingNotesAway) async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let model = try await stage.open()
        try stage.edit(model)
        let text = model.draft.export
        let window = try #require(stage.notes.window)
        stage.leave(away)
        #expect(stage.notes.window == nil)
        #expect(!window.isVisible)
        #expect(window.contentView == nil)
        #expect(model.draft == MeetingNotesDraft())
        #expect(stage.notes.holdsNotes)
        #expect(stage.notes.blocksUpdates)
        stage.reopen(atOnce: true)
        stage.coordinator.controlChanged()
        try await Task.sleep(for: .milliseconds(500))
        #expect(stage.notes.window == nil)
        #expect(stage.notes.holdsNotes)
        stage.comeBack(from: away)
        let back = try await stage.page()
        #expect(back.draft.export == text)
        #expect(back.hasUncopiedEdits)
        #expect(!stage.notes.holdsNotes)
        #expect(stage.notes.refusesToQuit())
    }

    @Test func nothingShowsWhileMacOSStillSaysTheScreenIsLocked() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        stage.leave(.lock)
        stage.session.send(.unlock)
        stage.reopen(atOnce: true)
        #expect(stage.notes.window == nil)
        stage.session.probed = SessionProbe(displayAsleep: false)
        stage.session.send(.unlock)
        stage.reopen(atOnce: true)
        #expect(!stage.coordinator.confirmedSession)
        #expect(stage.notes.window == nil)
        #expect(stage.notes.holdsNotes)
    }

    @Test func theRegularCheckKeepsEditsWhenItNoticesTheLockFirst() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let model = try await stage.open()
        try stage.edit(model)
        let text = model.draft.export
        stage.session.probed.screenLocked = true
        try await stage.wait("the page to close") { stage.notes.window == nil }
        #expect(model.draft == MeetingNotesDraft())
        stage.leave(.lock)
        #expect(stage.notes.holdsNotes)
        stage.comeBack(from: .lock)
        #expect(try await stage.page().draft.export == text)
    }

    @Test func lockingAgainBeforeTheQuotesLoadKeepsThem() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let model = try await stage.open()
        try stage.edit(model)
        let text = model.draft.export
        for _ in 0..<2 {
            stage.leave(.lock)
            stage.comeBack(from: .lock)
            stage.reopen(atOnce: true)
            #expect(stage.notes.model?.loading == true)
            #expect(stage.notes.model?.copy(notes: true) == false)
        }
        #expect(try await stage.page().draft.export == text)
    }

    @Test(arguments: ["request", "handled", "unlocked"])
    func aDeleteWhileAwayDropsTheEditsForGood(how: String) async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        stage.leave(.lock)
        #expect(stage.notes.holdsNotes)
        switch how {
        case "request":
            try stage.askToDelete()
            stage.notes.forgetDeleted()
            #expect(!stage.notes.holdsNotes)
        case "handled":
            stage.notes.forget()
            #expect(!stage.notes.holdsNotes)
        default: try stage.askToDelete()
        }
        stage.comeBack(from: .lock)
        stage.reopen(atOnce: true)
        #expect(stage.notes.window == nil)
        #expect(!stage.notes.holdsNotes)
        #expect(!stage.notes.blocksUpdates)
        try stage.control.update { $0.discardBuffersRequestedAt = nil }
        stage.reopen(atOnce: true)
        #expect(stage.notes.window == nil)
    }

    @Test func aDeleteAskedForJustBeforeTheLockStillWins() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        try stage.askToDelete()
        stage.leave(.lock)
        stage.comeBack(from: .lock)
        stage.reopen(atOnce: true)
        #expect(stage.notes.window == nil)
        #expect(!stage.notes.holdsNotes)
    }

    @Test func aHideRuleAddedWhileAwayLeavesOutItsQuotes() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.fixture.screen(4.5, app: "Vault")
        let model = try await stage.open()
        try stage.edit(model)
        #expect(model.draft.export.contains("order the ninety"))
        stage.leave(.lock)
        try stage.hide("test.Vault")
        stage.comeBack(from: .lock)
        let back = try await stage.page()
        #expect(!back.draft.export.contains("order the ninety"))
        #expect(back.draft.export.contains("I'll ask about the price."))
        #expect(back.draft.export.contains("Bring the table"))
        #expect(back.draft.notes == "Ninety held.")
        #expect(back.feedback.contains("no longer available"))
    }

    @Test func theMessageAboutMissingQuotesSurvivesAnotherLock() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.fixture.screen(4.5, app: "Vault")
        try stage.edit(try await stage.open())
        stage.leave(.lock)
        try stage.hide("test.Vault")
        for _ in 0..<2 {
            stage.comeBack(from: .lock)
            let back = try await stage.page()
            #expect(back.feedback.contains("no longer available"))
            stage.leave(.lock)
        }
        stage.comeBack(from: .lock)
        let last = try await stage.page()
        #expect(last.copy(notes: true))
        last.editNotes("Ninety held, two spare.")
        stage.leave(.lock)
        stage.comeBack(from: .lock)
        #expect(try await stage.page().feedback.isEmpty)
    }

    @Test func aDeleteRequestClosesAnOpenPage() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        stage.notes.forgetDeleted()
        #expect(stage.notes.window != nil)
        try stage.askToDelete()
        stage.notes.forgetDeleted()
        #expect(stage.notes.window == nil)
        #expect(!stage.notes.holdsNotes)
        try stage.edit(try await stage.open())
        stage.notes.forgetDeleted()
        #expect(stage.notes.window != nil)
        stage.notes.forget()
        let read = stage.notes.deleteRequest
        stage.notes.deleteRequest = { throw CocoaError(.fileReadCorruptFile) }
        try stage.edit(try await stage.open())
        stage.notes.deleteRequest = read
        stage.notes.forgetDeleted()
        #expect(stage.notes.window != nil)
    }

    @Test func aHideRuleAddedWhileUnlockedStillClearsTheEdits() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        try stage.hide("test.Vault")
        try await stage.wait("the page to close") { stage.notes.window == nil }
        #expect(!stage.notes.holdsNotes)
        stage.reopen()
        #expect(stage.notes.window == nil)
    }

    @Test func aLockReportedLateNeverShowsThePage() async throws {
        let stage = try await LockStage(settle: .seconds(1))
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        stage.leave(.screenOff)
        stage.comeBack(from: .screenOff)
        #expect(stage.notes.window == nil)
        stage.session.probed.screenLocked = true
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(stage.notes.window == nil)
        #expect(stage.notes.holdsNotes)
        stage.leave(.lock)
        stage.comeBack(from: .lock)
        #expect(stage.notes.window == nil)
        #expect(try await stage.page().draft.notes == "Ninety held.")
    }

    @Test func anUnreadableDeleteRequestKeepsThePageClosed() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let read = stage.notes.deleteRequest
        try stage.edit(try await stage.open())
        stage.leave(.lock)
        stage.notes.deleteRequest = { throw CocoaError(.fileReadCorruptFile) }
        stage.comeBack(from: .lock)
        stage.reopen(atOnce: true)
        stage.notes.forgetDeleted()
        #expect(stage.notes.window == nil)
        #expect(stage.notes.holdsNotes)
        stage.notes.deleteRequest = read
        stage.reopen(atOnce: true)
        #expect(try await stage.page().draft.notes == "Ninety held.")
    }

    @Test func anotherHistoryDropsTheEdits() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let other = try PanelSearchFixture()
        defer { other.clean() }
        try stage.edit(try await stage.open())
        stage.leave(.lock)
        stage.notes.reopen(
            context: other.context,
            atOnce: true,
            isAway: { false },
            canAccess: { true }
        )
        #expect(stage.notes.window == nil)
        #expect(!stage.notes.holdsNotes)
    }

    @Test func aLockDuringTheQuestionClosesItAndKeepsTheEdits() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        try stage.edit(try await stage.open())
        let window = try #require(stage.notes.window)
        window.performClose(nil)
        try await stage.wait("the question to appear") { window.attachedSheet != nil }
        let sheet = try #require(window.attachedSheet)
        stage.leave(.lock)
        #expect(!sheet.isVisible)
        #expect(stage.notes.question == nil)
        stage.comeBack(from: .lock)
        #expect(try await stage.page().draft.notes == "Ninety held.")
        #expect(stage.notes.question == nil)
    }

    @Test func untouchedAndCopiedNotesAreNotKept() async throws {
        let stage = try await LockStage()
        defer { stage.clean() }
        let model = try await stage.open()
        stage.leave(.lock)
        #expect(!stage.notes.holdsNotes)
        #expect(model.draft == MeetingNotesDraft())
        stage.comeBack(from: .lock)
        #expect(stage.notes.window == nil)
        let next = try await stage.open()
        try stage.edit(next)
        #expect(next.copy(notes: true))
        stage.leave(.lock)
        #expect(!stage.notes.holdsNotes)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(5)))
struct HeldMeetingNotesTests {
    private func model(_ fixture: PanelSearchFixture) async throws -> MeetingNotesModel {
        let model = MeetingNotesModel(
            context: fixture.context,
            range: try #require(MeetingNotesRange(start: fixture.start, end: fixture.start + 20)),
            app: .webex,
            canAccess: { true }
        )
        model.refresh()
        while model.loading { try await Task.sleep(for: .milliseconds(10)) }
        return model
    }

    @Test func whatIsKeptHasNoWordsFromTheCall() async throws {
        let fixture = try PanelSearchFixture()
        defer { fixture.clean() }
        try insertCall(into: fixture)
        let model = try await model(fixture)
        #expect(model.held() == nil)
        let question = try #require(model.draft.sections[.questions]?.first)
        model.set("Ask about water", for: question.id, in: .questions)
        model.editNotes("Ninety held.")
        let held = try #require(model.held())
        let all = String(reflecting: held)
        for words in ["price", "Agreed", "order the ninety", "hose"] {
            #expect(!all.contains(words))
        }
        #expect(all.contains("Ask about water") && all.contains("Ninety held."))
        #expect(held.typed(calendarAllowed: true).sections.values.joined().isEmpty)
        model.clear()
    }

    @Test func quotesReturnInPlaceOnlyFromLinesStillAllowed() async throws {
        let fixture = try PanelSearchFixture()
        defer { fixture.clean() }
        try insertCall(into: fixture)
        let model = try await model(fixture)
        let first = try #require(model.draft.sections[.todos]?.first)
        let added = model.add(to: .todos, after: first.id)
        model.set("Bring the table", for: added, in: .todos)
        let held = try #require(model.held())
        let typed = held.typed(calendarAllowed: true)
        #expect(typed.sections[.todos]?.map(\.id) == [added])
        let back = held.quotes(allowedBy: model.lines, in: .todos)
        #expect(back == [first])
        let placed = held.placing(back, in: typed.sections[.todos] ?? [])
        #expect(placed.map(\.id) == [first.id, added])
        #expect(!held.hidesQuotes(allowedBy: model.lines))
        let fewer = model.lines.filter { $0.recordID != first.source?.recordID }
        #expect(held.quotes(allowedBy: fewer, in: .todos).isEmpty)
        #expect(held.hidesQuotes(allowedBy: fewer))
        model.clear()
    }

    @Test func untouchedCalendarSuggestionsAreNotKept() throws {
        var draft = MeetingNotesDraft()
        draft.accept(MeetingInvite(title: "Lantern review", invited: ["Guest A"]))
        draft.notes = "Ninety held."
        let held = HeldMeetingNotes(draft, waitingFor: nil, filled: false)
        #expect(!String(reflecting: held).contains("Lantern"))
        #expect(!String(reflecting: held).contains("Guest A"))
        #expect(held.leftOutInvite)
        let typed = held.typed(calendarAllowed: true)
        #expect(typed.export == "Ninety held.")
        #expect(!typed.usedInvite && !typed.invitedNames)
    }

    @Test func whatWasLeftOutIsRememberedUntilThePageSaysSomethingElse() {
        var draft = MeetingNotesDraft()
        draft.notes = "Ninety held."
        let first = HeldMeetingNotes(
            draft,
            waitingFor: nil,
            filled: false,
            leftOutInvite: true,
            leftOutQuotes: true
        )
        let second = HeldMeetingNotes(draft, waitingFor: first, filled: false)
        #expect(second.leftOutInvite && second.leftOutQuotes)
        #expect(second.hidesQuotes(allowedBy: []))
        let later = HeldMeetingNotes(draft, waitingFor: nil, filled: false)
        #expect(!later.leftOutInvite && !later.leftOutQuotes)
    }

    @Test func aPageOnAScreenThatIsGoneIsNotReachable() {
        let laptop = NSRect(x: 0, y: 0, width: 1_440, height: 870)
        let display = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_055)
        let page = NSRect(x: 1_900, y: 100, width: 760, height: 790)
        #expect(MeetingNotesWindow.isReachable(page, on: [laptop, display]))
        #expect(!MeetingNotesWindow.isReachable(page, on: [laptop]))
        #expect(!MeetingNotesWindow.isReachable(page, on: []))
        let above = NSRect(x: 100, y: 500, width: 760, height: 790)
        #expect(!MeetingNotesWindow.isReachable(above, on: [laptop]))
    }

    @Test func editedSuggestionsNeedCalendarAccessAndTypedFieldsDoNot() throws {
        var draft = MeetingNotesDraft()
        draft.title = "My own title"
        draft.accept(MeetingInvite(title: "Lantern review", invited: ["Guest A", "Guest B"]))
        draft.participants = "Guest B"
        let held = HeldMeetingNotes(draft, waitingFor: nil, filled: false)
        #expect(!held.leftOutInvite)
        let again = HeldMeetingNotes(
            held.typed(calendarAllowed: true),
            waitingFor: nil,
            filled: false
        )
        for kept in [held, again] {
            let allowed = kept.typed(calendarAllowed: true)
            #expect(allowed.title == "My own title" && allowed.participants == "Guest B")
            #expect(allowed.usedInvite && allowed.invitedNames)
            let without = kept.typed(calendarAllowed: false)
            #expect(without.title == "My own title" && without.participants.isEmpty)
            #expect(!without.usedInvite && !without.invitedNames)
            #expect(!kept.leavesOutInvite(calendarAllowed: true))
            #expect(kept.leavesOutInvite(calendarAllowed: false))
        }
    }

    @Test func copyingIsRefusedWhenTheQuotesCouldNotLoad() async throws {
        let fixture = try PanelSearchFixture()
        defer { fixture.clean() }
        try insertCall(into: fixture)
        let first = try await model(fixture)
        first.toggle(try #require(first.draft.sections[.todos]?.first).id, in: .todos)
        let held = try #require(first.held())
        let settings = ConfigFile.url(in: fixture.context.dataDirectory)
        try Data("{".utf8).write(to: settings)
        let board = NSPasteboard(name: .init("recall-held-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let back = MeetingNotesModel(
            context: fixture.context,
            range: first.range,
            app: .webex,
            board: board,
            canAccess: { true }
        )
        back.restore(held)
        back.refresh()
        while back.loading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(back.status.contains("unavailable"))
        #expect(!back.copy(notes: true))
        #expect(back.feedback.contains("Refresh"))
        #expect(board.string(forType: .string) == nil)
        try Data("{}".utf8).write(to: settings)
        back.refresh()
        while back.loading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(back.copy(notes: true))
        #expect(board.string(forType: .string) == first.draft.export)
        first.clear()
        back.clear()
    }
}
