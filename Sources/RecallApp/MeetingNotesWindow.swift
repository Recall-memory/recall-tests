import AppKit
import RecallStorage
import SwiftUI

@MainActor
final class MeetingNotesWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private(set) var question: NSAlert?
    private var afterQuestion: (@MainActor () -> Void)?
    private var bounds: MeetingNotesRange?
    private let board: NSPasteboard
    private let present: @MainActor (NSWindow) -> Void
    private let reappear: @MainActor (NSWindow) -> Void

    private struct Opened {
        weak var database: RecallDatabase?
        let range: MeetingNotesRange
        let noticed: Date?
        let app: MeetingApp
        let source: CallSource?
        let microphoneOnly: Bool
        let soundLost: Bool
        let soundCameLate: Bool
        let ranOut: Int?
        let isIncomplete: @MainActor () -> Bool
        let deleteRequest: Date?
        let knowsDeleteRequest: Bool
    }

    private struct Held {
        let notes: HeldMeetingNotes
        let opened: Opened
        let frame: NSRect
        let isMiniaturized: Bool
    }

    private var opened: Opened?
    private var held: Held?
    var holdsNotes: Bool { held != nil }
    var deleteRequest: @MainActor () throws -> Date? = { throw CocoaError(.featureUnsupported) }
    private let settle: Duration
    private var openSince: ContinuousClock.Instant?
    private var secondLook: Task<Void, Never>?

    init(
        board: NSPasteboard = .general,
        present: @escaping @MainActor (NSWindow) -> Void = { window in
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        },
        reappear: @escaping @MainActor (NSWindow) -> Void = { $0.orderFrontRegardless() },
        settle: Duration = .seconds(2)
    ) {
        self.settle = settle
        self.board = board
        self.present = present
        self.reappear = reappear
    }

    private func hold(_ notes: HeldMeetingNotes?) {
        guard let notes, let opened, let window else { return }
        forgetFirstLook()
        held = Held(
            notes: notes,
            opened: opened,
            frame: window.frame,
            isMiniaturized: window.isMiniaturized
        )
    }

    private func forgetFirstLook() {
        openSince = nil
        secondLook?.cancel()
        secondLook = nil
    }

    private func looksSettled(again: @escaping @MainActor () -> Void) -> Bool {
        let now = ContinuousClock.now
        let since = openSince ?? now
        openSince = since
        if since.duration(to: now) >= settle { return true }
        if secondLook == nil {
            secondLook = Task { [weak self, settle] in
                try? await Task.sleep(for: settle)
                guard !Task.isCancelled else { return }
                self?.secondLook = nil
                again()
            }
        }
        return false
    }

    func closeWhileAway() {
        forgetFirstLook()
        hold(model?.held())
        close()
    }

    func forget() {
        forgetFirstLook()
        held = nil
        close()
    }

    func forgetDeleted() {
        guard let request = try? deleteRequest() else { return }
        if let held, request != held.opened.deleteRequest { self.held = nil }
        if let opened, opened.knowsDeleteRequest, request != opened.deleteRequest { forget() }
    }

    @discardableResult
    func reopen(
        context: CaptureContext,
        atOnce: Bool = false,
        isAway: @escaping @MainActor () -> Bool,
        canAccess: @escaping @MainActor () -> Bool
    ) -> Bool {
        guard let held, window == nil else { return false }
        guard !isAway(), canAccess() else {
            forgetFirstLook()
            return false
        }
        guard let database = held.opened.database, database === context.database else {
            self.held = nil
            return false
        }
        do {
            guard try deleteRequest() == held.opened.deleteRequest else {
                self.held = nil
                return false
            }
        } catch {
            forgetFirstLook()
            return false
        }
        let settled = looksSettled { [weak self] in
            self?.reopen(context: context, isAway: isAway, canAccess: canAccess)
        }
        guard settled || atOnce else { return false }
        forgetFirstLook()
        self.held = nil
        open(
            held.opened,
            context: context,
            held: held,
            staysMiniaturized: held.isMiniaturized && !atOnce,
            isAway: isAway,
            canAccess: canAccess
        )
        return true
    }

    private func revealIfOpen(_ range: MeetingNotesRange, app: MeetingApp) -> Bool {
        guard let window, let model, model.checkAccess() else { return false }
        if bounds != range || model.app != app {
            guard model.keepOpenForEdits() else { return false }
        }
        present(window)
        return true
    }

    private(set) var model: MeetingNotesModel?
    private var accessTimer: Timer?

    func show(
        context: CaptureContext,
        start: Date,
        end: Date,
        noticed: Date?,
        app: MeetingApp,
        source: CallSource? = nil,
        microphoneOnly: Bool,
        soundLost: Bool,
        soundCameLate: Bool,
        ranOut: Int? = nil,
        isIncomplete: @escaping @MainActor () -> Bool,
        isAway: @escaping @MainActor () -> Bool = { false },
        canAccess: @escaping @MainActor () -> Bool
    ) {
        guard canAccess(), let range = MeetingNotesRange(start: start, end: end) else { return }
        if revealIfOpen(range, app: app) { return }
        close()
        var request: Date?
        var knowsRequest = false
        do {
            request = try deleteRequest()
            knowsRequest = true
        } catch {}
        let opened = Opened(
            database: context.database,
            range: range,
            noticed: noticed,
            app: app,
            source: source,
            microphoneOnly: microphoneOnly,
            soundLost: soundLost,
            soundCameLate: soundCameLate,
            ranOut: ranOut,
            isIncomplete: isIncomplete,
            deleteRequest: request,
            knowsDeleteRequest: knowsRequest
        )
        open(opened, context: context, held: nil, isAway: isAway, canAccess: canAccess)
    }

    private func open(
        _ opened: Opened,
        context: CaptureContext,
        held: Held?,
        staysMiniaturized: Bool = false,
        isAway: @escaping @MainActor () -> Bool,
        canAccess: @escaping @MainActor () -> Bool
    ) {
        self.opened = opened
        bounds = opened.range
        let model = MeetingNotesModel(
            context: context,
            range: opened.range,
            app: opened.app,
            source: opened.source,
            board: board,
            noticed: opened.noticed,
            microphoneOnly: opened.microphoneOnly,
            soundLost: opened.soundLost,
            soundCameLate: opened.soundCameLate,
            ranOut: opened.ranOut,
            isIncomplete: opened.isIncomplete,
            isAway: isAway,
            canAccess: canAccess
        )
        if let held { model.restore(held.notes) }
        let window = ClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isRestorable = false
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.backgroundColor = .textBackgroundColor
        let host = NSHostingView(rootView: MeetingNotesPage(model: model))
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        window.title = "Recall meeting notes"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = host
        window.contentMinSize = NSSize(width: 580, height: 480)
        self.model = model
        self.window = window
        model.accessLost = { [weak self] kept in
            self?.hold(kept)
            self?.close()
        }
        accessTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.model?.checkCoverage() }
        }
        if let held {
            window.setFrame(held.frame, display: false)
            if !Self.isReachable(held.frame, on: NSScreen.screens.map(\.visibleFrame)) {
                window.center()
            }
            if staysMiniaturized { window.miniaturize(nil) } else { reappear(window) }
        } else {
            window.center()
            present(window)
        }
        model.refresh()
    }

    static func isReachable(_ frame: NSRect, on screens: [NSRect]) -> Bool {
        let bar = NSRect(x: frame.minX, y: frame.maxY - 28, width: frame.width, height: 28)
        return screens.contains {
            let shown = $0.intersection(bar)
            return shown.width >= 100 && shown.height >= 14
        }
    }

    enum Moment {
        case closing, quitting, refusedQuit
    }

    var holdsUncopiedEdits: Bool {
        guard let model, model.checkAccess() else { return false }
        return model.hasUncopiedEdits
    }

    var blocksUpdates: Bool { held != nil || model?.hasUncopiedEdits == true }

    var updateWait: UpdateWait? { blocksUpdates ? .held(.userInteraction) : nil }

    func refusesToQuit() -> Bool {
        guard holdsUncopiedEdits else { return false }
        askBeforeDiscarding(.refusedQuit) {}
        window?.level = .floating
        window?.orderFrontRegardless()
        return true
    }

    func askBeforeDiscarding(
        _ moment: Moment = .closing,
        then proceed: @escaping @MainActor () -> Void
    ) {
        guard let window, holdsUncopiedEdits else {
            proceed()
            return
        }
        afterQuestion = proceed
        if window.isMiniaturized { window.deminiaturize(nil) }
        present(window)
        if let question {
            word(question, for: moment)
            question.layout()
            return
        }
        let alert = NSAlert()
        word(alert, for: moment)
        alert.addButton(withTitle: "Copy Notes")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Discard Edits")
        discard.markDestructive()
        discard.keyEquivalent = "\u{7F}"
        discard.keyEquivalentModifierMask = .command
        alert.window.preventsApplicationTerminationWhenModal = false
        question = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            guard let self, let alert, question === alert else { return }
            alert.window.orderOut(nil)
            answer(response)
        }
    }

    private func word(_ alert: NSAlert, for moment: Moment) {
        alert.messageText =
            switch moment {
            case .closing: "Copy your meeting notes before closing?"
            case .quitting: "Copy your meeting notes before quitting Recall?"
            case .refusedQuit: "Recall didn’t quit because of your meeting notes"
            }
        alert.informativeText =
            moment == .refusedQuit
            ? "Recall doesn’t save meeting notes. Copy or discard your edits, then quit, log out or update again."
            : "Recall doesn’t save meeting notes. If you don’t copy them, your edits will be lost."
    }

    private func answer(_ response: NSApplication.ModalResponse) {
        let proceed = afterQuestion
        question = nil
        afterQuestion = nil
        window?.level = .normal
        guard let model, model.checkAccess() else { return }
        switch response {
        case .alertFirstButtonReturn:
            guard model.copy(notes: true), !model.waitsForQuotes else { return }
        case .alertThirdButtonReturn: break
        default: return
        }
        close()
        guard let proceed else { return }
        RunLoopCall.soon { MainActor.assumeIsolated { proceed() } }
    }

    func close() {
        let sheet = question?.window
        question = nil
        afterQuestion = nil
        if let sheet {
            window?.endSheet(sheet, returnCode: .abort)
            sheet.orderOut(nil)
        }
        bounds = nil
        opened = nil
        accessTimer?.invalidate()
        accessTimer = nil
        model?.clear()
        model = nil
        window?.delegate = nil
        window?.undoManager?.removeAllActions()
        window?.contentView = nil
        let previous = window
        window = nil
        previous?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window, holdsUncopiedEdits else { return true }
        if question == nil { askBeforeDiscarding {} }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        closing.undoManager?.removeAllActions()
        closing.contentView = nil
        window = nil
        close()
    }
}

private final class ClosableWindow: NSWindow {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        guard super.makeFirstResponder(responder) else { return false }
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "w" {
            performClose(nil)
            return true
        }
        guard attachedSheet == nil, let editor = firstResponder as? NSTextView else {
            return super.performKeyEquivalent(with: event)
        }
        switch (flags, key) {
        case (.command, "a"): editor.selectAll(nil)
        case (.command, "c"): editor.copy(nil)
        case (.command, "x"): editor.cut(nil)
        case (.command, "v"): editor.paste(nil)
        case (.command, "z"): editor.undoManager?.undo()
        case ([.command, .shift], "z"): editor.undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

@MainActor
final class MeetingNotesModel: ObservableObject {
    let range: MeetingNotesRange
    let app: MeetingApp
    private let callSource: CallSource?
    var appName: String { callSource?.name ?? app.displayName }
    private var hearsBrowser: Bool { app == .meet || callSource?.isBrowser == true }
    private let noticed: Date?
    let microphoneOnly: Bool
    let soundLost: Bool
    let soundCameLate: Bool
    private let ranOut: Int?
    @Published var draft = MeetingNotesDraft() {
        didSet {
            let copied = [Self.copiedNote, Self.copiedWithoutQuotesNote]
            if copied.contains(feedback), draft != oldValue { feedback = "" }
        }
    }
    private static let copiedNote = "Copied notes and edited fields."
    static let copiedWithoutQuotesNote =
        "Copied without the quotes and any lines you changed in them. Keep this page open. "
        + "Once Recall’s settings file is back, choose Refresh Transcript and copy again."
    static let onlyQuotesNote =
        "Nothing was copied. Your changes are in quotes, and those can’t load while Recall’s "
        + "settings file is missing. Keep this page open. Once the file is back, choose Refresh Transcript."
    private static let inviteNote =
        "Calendar suggestions were left out. Choose Fill From Calendar to add them again."
    private static let quotesNote =
        "Some quotes are no longer available. Review your edited draft before copying."
    private static let reloadNote =
        "Your quotes haven’t loaded, so nothing was copied. Refresh, then copy again."
    private static let waitNote = "Still checking the transcript. Copy again in a moment."
    private var edited = false
    private var filled = false
    private var known = Set<Int64>()
    private var copied: (text: String, change: Int)?
    private var awaited: HeldMeetingNotes?
    private let isAway: @MainActor () -> Bool
    private let board: NSPasteboard

    private var hasEdits: Bool {
        edited || !draft.title.isEmpty || !draft.participants.isEmpty
    }

    var waitsForQuotes: Bool { awaited != nil }

    var hasUncopiedEdits: Bool {
        if awaited != nil { return true }
        let text = draft.export
        guard hasEdits, !text.isEmpty else { return false }
        return copied?.text != text || copied?.change != board.changeCount
    }

    func editNotes(_ text: String) {
        edited = true
        draft.notes = text
    }

    func set(_ text: String, for id: UUID, in section: MeetingNotesSection) {
        guard let index = draft.sections[section]?.firstIndex(where: { $0.id == id }),
            draft.sections[section]?[index].text != text
        else { return }
        edited = true
        draft.sections[section]?[index].text = text
    }

    func toggle(_ id: UUID, in section: MeetingNotesSection) {
        guard let index = draft.sections[section]?.firstIndex(where: { $0.id == id }) else {
            return
        }
        edited = true
        draft.sections[section]?[index].done.toggle()
    }

    func add(to section: MeetingNotesSection, after id: UUID? = nil) -> UUID {
        let item = MeetingNotesItem()
        var items = draft.sections[section] ?? []
        let index = items.firstIndex { $0.id == id }.map { $0 + 1 } ?? items.count
        items.insert(item, at: index)
        edited = true
        draft.sections[section] = items
        return item.id
    }

    func removeBlank(_ id: UUID, in section: MeetingNotesSection) -> UUID? {
        guard var items = draft.sections[section],
            let index = items.firstIndex(where: { $0.id == id }), items[index].isBlank
        else { return nil }
        items.remove(at: index)
        edited = true
        draft.sections[section] = items
        return items.isEmpty ? nil : items[max(0, index - 1)].id
    }

    @Published private(set) var feedback = ""
    @Published private(set) var matching = false
    private let reader = MeetingInviteReader()
    private var lookup: Task<Void, Never>?
    @Published private(set) var lines: [MeetingNotesLine] = []
    @Published private(set) var status = ""
    @Published private(set) var loading = false {
        didSet { if !loading, feedback == Self.waitNote { feedback = "" } }
    }
    @Published private(set) var concern: String?
    var accessLost: ((HeldMeetingNotes?) -> Void)?
    private var context: CaptureContext?
    private var canAccess: (@MainActor () -> Bool)?
    private let isIncomplete: @MainActor () -> Bool
    @Published private(set) var incomplete = false
    @Published private(set) var endsMidSpeech = false
    @Published private(set) var missesSound = false
    var coverageIncomplete: Bool { incomplete || endsMidSpeech }
    static let browserNote =
        "These notes use sound from the whole browser. Other tabs, private windows, windows Recall can’t read or another call may be in them."
    static let silentNote =
        "No sound from the browser was recorded, so other people may be missing."
    static let incompleteNote = "Coverage is incomplete. Parts of this call may be missing."
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(
        context: CaptureContext,
        range: MeetingNotesRange,
        app: MeetingApp,
        source: CallSource? = nil,
        board: NSPasteboard = .general,
        noticed: Date? = nil,
        microphoneOnly: Bool = false,
        soundLost: Bool = false,
        soundCameLate: Bool = false,
        ranOut: Int? = nil,
        isIncomplete: @escaping @MainActor () -> Bool = { false },
        isAway: @escaping @MainActor () -> Bool = { false },
        canAccess: @escaping @MainActor () -> Bool
    ) {
        self.board = board
        self.isIncomplete = isIncomplete
        self.isAway = isAway
        incomplete = isIncomplete()
        self.context = context
        self.range = range
        self.app = app
        callSource = source
        self.noticed = noticed
        self.microphoneOnly = microphoneOnly
        self.soundLost = soundLost
        self.soundCameLate = soundCameLate
        self.ranOut = ranOut
        self.canAccess = canAccess
    }

    @discardableResult
    func checkAccess() -> Bool {
        guard canAccess?() == true, !draft.usedInvite || reader.authorized else {
            let lost = accessLost
            let kept = isAway() ? held() : nil
            clear()
            lost?(kept)
            return false
        }
        return true
    }

    func held() -> HeldMeetingNotes? {
        guard hasUncopiedEdits else { return nil }
        let held = HeldMeetingNotes(
            draft,
            waitingFor: awaited,
            filled: filled,
            leftOutInvite: feedback.contains(Self.inviteNote),
            leftOutQuotes: feedback.contains(Self.quotesNote)
        )
        guard edited || !held.draft.title.isEmpty || !held.draft.participants.isEmpty else {
            return nil
        }
        return held
    }

    func restore(_ held: HeldMeetingNotes) {
        draft = held.typed(calendarAllowed: reader.authorized)
        edited = true
        filled = held.filled
        awaited = held.hasQuotes ? held : nil
        feedback = note(
            quotes: held.leftOutQuotes,
            invite: held.leavesOutInvite(calendarAllowed: reader.authorized)
        )
    }

    private func note(quotes: Bool, invite: Bool) -> String {
        [quotes ? Self.quotesNote : nil, invite ? Self.inviteNote : nil]
            .compactMap(\.self).joined(separator: " ")
    }

    private func bringBackQuotes(of held: HeldMeetingNotes) {
        awaited = nil
        for section in MeetingNotesSection.allCases {
            draft.sections[section] = held.placing(
                held.quotes(allowedBy: lines, in: section),
                in: draft.sections[section] ?? []
            )
        }
    }

    func checkCoverage() {
        guard checkAccess(), incomplete != isIncomplete() else { return }
        refresh()
    }

    func refresh() {
        guard checkAccess(), let context else { return }
        incomplete = isIncomplete()
        if !warnings.isEmpty { warnPartial() }
        task?.cancel()
        generation = UUID()
        let token = generation
        lines = []
        missesSound = false
        concern = nil
        loading = true
        status = "Loading permitted transcript…"
        task = Task { [weak self, range, app, hearsBrowser, microphoneOnly, noticed] in
            do {
                let preview = try await MeetingNotesPreview.load(
                    context: context,
                    range: range,
                    micOnly: microphoneOnly,
                    expectsSound: (hearsBrowser || app == .other) && !microphoneOnly,
                    noticed: noticed
                )
                guard let self, !Task.isCancelled, token == generation, checkAccess() else {
                    return
                }
                lines = preview.lines
                endsMidSpeech = preview.endsMidSpeech
                missesSound = preview.missesSound
                let present = Set(lines.compactMap(\.recordID))
                if let held = awaited {
                    bringBackQuotes(of: held)
                    if held.hidesQuotes(allowedBy: lines) {
                        feedback = note(
                            quotes: true,
                            invite: held.leavesOutInvite(calendarAllowed: reader.authorized)
                        )
                    }
                } else if edited, filled, !known.isEmpty {
                    let quoted = draft.sections.values.joined().compactMap(\.source?.recordID)
                    if !present.isSuperset(of: quoted) {
                        feedback = Self.quotesNote
                    } else if !present.isSubset(of: known) {
                        feedback = "Your edits were kept. New speech is in the transcript."
                    }
                }
                known = present
                let partial = preview.partial || !warnings.isEmpty
                if !edited || !filled { fill(preview.lines, partial: partial) }
                if partial { warnPartial() }
                loading = false
                status =
                    (preview.partial
                        ? "Partial preview of the first \(MeetingNotesPreview.limit) segments. "
                        : "")
                    + (lines.isEmpty
                        ? "No permitted transcript found in this preview. Speech may be missing or processing."
                        : "Hidden and boundary-crossing speech is withheld. Refresh for late transcripts.")
                concern = preview.partial || lines.isEmpty ? status : nil
            } catch {
                guard let self, !Task.isCancelled, token == generation, checkAccess() else {
                    return
                }
                lines = []
                loading = false
                status = "Transcript unavailable. Refresh to try again."
                concern = status
                if !edited { fill([], partial: false) }
                if !warnings.isEmpty { warnPartial() }
            }
        }
    }

    private func fill(_ lines: [MeetingNotesLine], partial: Bool) {
        let picks = MeetingHighlights.picks(lines: lines)
        let shown = draft.sections
        var sections = Dictionary(grouping: picks) { MeetingNotesSection($0.cue) }
            .mapValues { $0.map(MeetingNotesItem.init) }
        for (section, items) in sections {
            sections[section] = items.map { $0.reusing(shown[section] ?? []) }
        }
        for (section, items) in shown {
            sections[section, default: []] += items.filter { $0.source == nil }
        }
        draft.warning = picks.isEmpty ? "" : MeetingHighlights.warning(partial: partial)
        draft.sections = sections
        filled = !picks.isEmpty
    }

    private func warnPartial() {
        if !draft.warning.isEmpty { draft.warning = MeetingHighlights.warning(partial: true) }
    }

    var notices: [String] {
        warnings + (microphoneOnly ? [source] : []) + (concern.map { [$0] } ?? [])
    }

    func useSuggestions() {
        guard checkAccess(), !matching else { return }
        matching = true
        let requested = draft.edits
        feedback = "Checking Calendar…"
        lookup = Task { [weak self, reader, range, app] in
            guard self?.checkAccess() == true, !Task.isCancelled else { return }
            let allowed = await reader.authorizeFromButton()
            guard !Task.isCancelled, self?.checkAccess() == true else { return }
            guard allowed else {
                self?.matching = false
                self?.feedback = "Calendar access is off. You can add a title and names yourself."
                return
            }
            let invite = await reader.match(app: app, start: range.start, end: range.end)
            guard let self, !Task.isCancelled, checkAccess() else { return }
            matching = false
            guard reader.authorized, let invite else {
                feedback = "No unique usable invitation available."
                return
            }
            let previous = draft
            draft.accept(invite, requestedAt: requested)
            feedback =
                draft == previous
                ? "No suggestions for the empty fields."
                : "Check the unverified invitation details before copying."
        }
    }

    var source: String {
        if microphoneOnly {
            return
                "Microphone only. \(appName)’s sound wasn’t added, so other people may be missing. May include unrelated speech."
        }
        if callSource?.isBrowser == true { return Self.browserNote }
        return hearsBrowser
            ? "Microphone and sound from every tab in the browser. May include other tabs, another call and unrelated speech."
            : "Microphone and system audio may include unrelated speech."
    }

    private func ranOutNote(after minutes: Int) -> String {
        "Recall stopped by itself because \(appName) hadn’t used your microphone for \(minutes) minutes or more. If the call went on, the rest isn’t in these notes."
    }

    var gap: String {
        if soundCameLate {
            return
                "Coverage is incomplete. \(appName)’s sound was on for only part of this call, so other people may be missing."
        }
        return soundLost
            ? "Coverage is incomplete. \(appName)’s sound stopped during this call, so other people may be missing."
            : Self.incompleteNote
    }

    private var silentNote: String {
        hearsBrowser
            ? Self.silentNote
            : "No sound from \(appName) was recorded, so other people may be missing."
    }

    var warnings: [String] {
        (missesSound ? [silentNote] : []) + (coverageIncomplete ? [gap] : [])
            + (ranOut.map { [ranOutNote(after: $0)] } ?? [])
    }

    var contextText: String {
        var text = draft.context(range: range, micOnly: microphoneOnly)
        if hearsBrowser, !microphoneOnly {
            text +=
                callSource?.isBrowser == true
                ? "\n" + Self.browserNote
                : "\nSystem audio covers every tab in the browser. Some of it may be from other tabs or another call."
        }
        return ([text] + warnings).joined(separator: "\n")
    }

    @discardableResult
    func copy(notes: Bool) -> Bool {
        guard checkAccess() else { return false }
        let lacksQuotes = notes && awaited != nil && !loading && settingsAreLost
        if notes, !lacksQuotes, awaited != nil || (loading && filled && !edited) {
            feedback = loading ? Self.waitNote : Self.reloadNote
            return false
        }
        let text = notes ? draft.export : contextText
        guard !text.isEmpty else {
            feedback =
                lacksQuotes
                ? Self.onlyQuotesNote : "Enter a title, labels or notes before copying."
            return false
        }
        let change = board.clearContents()
        guard board.setString(text, forType: .string) else {
            feedback = "Could not write to the clipboard. Try copying again."
            return false
        }
        if notes { copied = (text, change) }
        feedback =
            lacksQuotes
            ? Self.copiedWithoutQuotesNote
            : notes ? Self.copiedNote : "Copied interval, request and any labels."
        return true
    }

    private var settingsAreLost: Bool {
        context.map { SettingsFileMark.settingsAreLost(in: $0.dataDirectory) } ?? false
    }

    func keepOpenForEdits() -> Bool {
        guard hasEdits else { return false }
        feedback =
            "Another meeting is ready. Copy your edits and close this draft before opening the next one."
        return true
    }

    func clear() {
        task?.cancel()
        task = nil
        lookup?.cancel()
        lookup = nil
        matching = false
        feedback = ""
        generation = UUID()
        context = nil
        canAccess = nil
        accessLost = nil
        awaited = nil
        draft = MeetingNotesDraft()
        edited = false
        filled = false
        known = []
        copied = nil
        concern = nil
        lines = []
        missesSound = false
        status = ""
        loading = false
    }
}
