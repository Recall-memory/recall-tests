import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import Testing

@testable import RecallApp

private func screen(_ text: String, at time: TimeInterval, app: String = "Notes") -> SearchItem {
    let moment = Moment(
        timestamp: Date(timeIntervalSince1970: time),
        appName: app,
        bundleID: "com.example.\(app)",
        windowTitle: "\(app) window",
        text: text,
        source: .accessibility,
        updatedAt: Date(timeIntervalSince1970: time + 5)
    )
    return SearchItem(source: .screen(moment), snippet: text, score: 1, foundBy: [.keyword])
}

private func speech(_ text: String, at time: TimeInterval) -> SearchItem {
    let record = TranscriptRecord(
        id: 4,
        audioSegmentID: 2,
        stream: .mic,
        startedAt: Date(timeIntervalSince1970: time),
        endedAt: Date(timeIntervalSince1970: time + 200),
        text: text
    )
    return SearchItem(source: .audio(record), snippet: text, score: 1, foundBy: [.keyword])
}

@MainActor
private func settings(_ section: SettingsSection) -> SettingsModel {
    let model = SettingsModel(
        dataDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString),
        usage: { nil },
        handle: { _ in }
    )
    model.present(section, state: MenuState())
    return model
}

@MainActor
private final class ClosedRemote: RemoteSetupModel {
    var connection: RemoteSetupConnection?
    var proposed: String?
    var status = "Off"
    var checking = false
    var suspended = false
    var imagesEnabled = false
    var stopping = false
    var invalid = false
    var quitBlocked = false
    var lastHandshake: Date?
    var urlStatus = ""
    var copyStatus = ""

    func setupClosed() {}
    func setupFocused() {}
    func checkRoute() -> Task<Void, Never>? { nil }
    func pair(images: Bool, full: Bool) {}
    func copyURL(_ expected: FunnelServer) {}
    func copyAuthorization(for pairingID: UUID) {}
    func stop() {}
    func retry() {}
}

@MainActor
@Test func searchResultsNameEveryMomentTheyShow() throws {
    let model = SearchPanelModel()
    model.request.query = "ledger"
    #expect(OwnWindowScene.view(of: model, windowID: 9)?.moments.isEmpty == true)
    model.accept(
        SearchResponse(
            items: [screen("first", at: 1_000), speech("said", at: 2_000)],
            mode: .keyword
        ),
        for: model.request
    )
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
    #expect(view.title == "Quick Search")
    #expect(view.moments.count == 1 && view.transcripts.count == 1)
    #expect(view.text.contains("Search: ledger"))
    #expect(view.text.contains("first") && view.text.contains("said"))
}

@MainActor
@Test func resultsForEarlierWordsAreNamedWhileTheyStayOnScreen() throws {
    let model = SearchPanelModel()
    model.request.query = "ledg"
    model.accept(
        SearchResponse(
            items: [screen("first", at: 1_000), speech("said", at: 2_000)],
            mode: .keyword
        ),
        for: model.request
    )
    model.request.query = "ledger"
    #expect(model.loading && !model.searching)
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
    #expect(view.moments.count == 1 && view.transcripts.count == 1)
    #expect(view.text.contains("first") && view.text.contains("said"))

    model.request.query = "orange"
    #expect(model.searching)
    #expect(model.listTitle.contains("ledg"))
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    #expect(OwnWindowScene.waits(for: model))
}

@MainActor
@Test func anOpenedMemoryNamesItsNeighboursAndThePictureOnScreen() throws {
    let model = SearchPanelModel()
    let opened = screen("opened", at: 1_000)
    model.detail = opened
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    let player = MomentDetailModel()
    model.detailPlayer = player
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    guard case .screen(let moment) = opened.source,
        case .screen(let neighbour) = screen("beside", at: 1_100).source,
        case .audio(let said) = speech("said", at: 990).source
    else { return }
    let frame = FrameRecord(
        id: 7,
        capturedAt: moment.timestamp,
        displayID: 1,
        videoSegmentID: 3,
        offsetMilliseconds: 0,
        momentRowID: 1
    )
    player.snapshot = MomentDetailSnapshot(
        moments: [neighbour],
        transcripts: [said],
        frames: [frame]
    )
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
    #expect(view.title == "Opened memory")
    #expect(view.moments.map(\.id) == [moment.id, neighbour.id])
    #expect(view.transcripts.compactMap(\.id) == [4])
    #expect(view.frames == [frame])
    player.loading = false
    #expect(!OwnWindowScene.waits(for: model))
    player.frameLoading = true
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    #expect(OwnWindowScene.waits(for: model))
    model.detailPlayer = nil
    #expect(OwnWindowScene.waits(for: model))
    model.detail = nil
    #expect(!OwnWindowScene.waits(for: model))
}

@MainActor
@Test func aListThatAddsRecallsNewestRecordingsByItselfIsNeverRecorded() throws {
    let model = SearchPanelModel()
    let moment = Moment(
        timestamp: Date(timeIntervalSince1970: 1_000),
        appName: OwnApp.name,
        bundleID: OwnApp.bundleID,
        windowTitle: "Quick Search",
        text: "saved",
        source: .accessibility
    )
    let own = SearchItem(source: .screen(moment), snippet: "saved", score: 1, foundBy: [.keyword])
    for (query, items, recorded) in [
        ("", [own], false), ("  ", [screen("other", at: 900), own], false),
        ("saved", [own], true), ("", [screen("other", at: 900)], true),
    ] {
        model.request.query = query
        model.accept(SearchResponse(items: items, mode: .keyword), for: model.request)
        let view = OwnWindowScene.view(of: model, windowID: 9, more: true)
        #expect((view != nil) == recorded, "\(query) \(items.count)")
        #expect(OwnWindowScene.view(of: model, windowID: 9) != nil)
    }
}

@MainActor
@Test func aSearchThatOnlyNamesAnAppIsLeftOut() {
    let model = SearchPanelModel()
    #expect(OwnWindowScene.view(of: model, windowID: 9) != nil)
    model.request.app = "Vault"
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    model.request.app = nil
    #expect(OwnWindowScene.view(of: model, windowID: 9) != nil)
    let words = speech("words", at: 0)
    #expect(OwnWindowScene.vouches(for: nil, in: [words]))
    #expect(!OwnWindowScene.vouches(for: "Vault", in: [words]))
    #expect(OwnWindowScene.vouches(for: "Notes", in: [words, screen("words", at: 0)]))
}

@MainActor
@Test func aTimelineCoversItsWholeSelectionAndReplayIsLeftOut() throws {
    let model = SearchPanelModel()
    model.showTimeline([screen("one", at: 1_000), screen("two", at: 5_000)])
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
    #expect(view.title == "Timeline")
    #expect(view.moments.count == 2 && view.spans.count == 2)
    let player = TimelinePlayerModel()
    player.configureRecent(seconds: 30)
    model.timeline = TimelineSession(items: [], canAccess: { true }, player: player)
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
}

@MainActor
@Test func onlyCheckedSettingsPagesAreRecorded() throws {
    let model = SearchPanelModel()
    for section in SettingsSection.allCases {
        model.showSettings(settings(section), starting: false)
        let view = OwnWindowScene.view(of: model, windowID: 9)
        let expected = ![.cloudApps, .hiddenApps, .diagnostics, .neverRecorded].contains(section)
        #expect((view != nil) == expected, "\(section.rawValue)")
        #expect(view?.moments.isEmpty != false && view?.spans.isEmpty != false)
        model.settings?.query = "grok"
        #expect(OwnWindowScene.view(of: model, windowID: 9) == nil, "\(section.rawValue)")
        model.settings?.query = ""
        #expect((OwnWindowScene.view(of: model, windowID: 9) != nil) == expected)
        model.settings?.isTyping = true
        #expect(OwnWindowScene.view(of: model, windowID: 9) == nil, "\(section.rawValue)")
    }
}

@MainActor
@Test func aNewKindOfSettingsPageMustBeAllowedByNameBeforeItIsRecorded() {
    let known: Set<String> = [
        "section", "firstSearchExpanded", "state", "loginStatus", "permissions", "receipt",
        "hiddenApps", "hiddenAppsUnavailable", "dataDirectory", "hotKeys", "quickSearchShortcut",
        "contextRange", "meetings", "presentation", "check", "login", "usage", "storage", "handle",
        "page", "remote", "pageChanged", "endGuide", "oldRecordings", "query", "matchIndex", "mark",
        "searchRequests", "isTyping", "neverRecorded", "exclusionsInUse", "isMoreOpen",
        "$observationRegistrar",
    ]
    let stored = Mirror(reflecting: settings(.aiApps)).children.compactMap(\.label).map {
        $0.hasPrefix("_") ? String($0.dropFirst()) : $0
    }
    let added = Set(stored).subtracting(known)
    #expect(
        added.isEmpty,
        """
        SettingsModel gained \(added.sorted()). If it opens another page or shows a key, code or \
        address, leave that out in OwnWindowScene.view(of:windowID:) first, then add it here.
        """
    )
}

@MainActor
@Test func theFoldedBackupTextIsSavedOnlyWhileItIsOpen() throws {
    let model = SearchPanelModel()
    model.showSettings(settings(.storage), starting: false)
    model.settings?.state.fullBackup = FullBackupStatus()
    for isOpen in [false, true, false] {
        model.settings?.isMoreOpen = isOpen
        let text = try #require(OwnWindowScene.view(of: model, windowID: 9)).text
        #expect(text.contains(FullBackupStatus.howItWorksTitle))
        #expect(text.contains(FullBackupStatus.whatWouldGo) == isOpen)
    }
}

@MainActor
@Test func theChoiceStartsOffAndSavesOnlyItself() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-own-window-choice-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try RecordingControl(dataDirectory: folder).write(RecordingState())
    let controller = AppController(control: RecordingControl(dataDirectory: folder))
    #expect(controller.state.control.ownWindows == .off)
    try controller.perform(.recordOwnWindows(.whileMarking))
    var expected = RecordingState()
    expected.ownWindows = .whileMarking
    #expect(try controller.control.read() == expected)
    #expect(controller.state.control.ownWindows == .whileMarking)
    try controller.perform(.recordOwnWindows(.off))
    #expect(try controller.control.read() == RecordingState())
    #expect(OwnWindowRecording.allCases.map(\.title) == ["Off", "While Marking", "Always"])
    for part in [
        "as pictures and text while one is in front", "Deleting anything also deletes",
        "every recording of a Recall window made since then",
    ] {
        #expect(OwnWindowRecording.settingsNote.contains(part), "\(part)")
    }
    for part in [
        "excluded or hid from AI apps", "no saved list of its apps", "Steady Video Sampling",
        "Menus, dialogs, approvals, Never Recorded, Cloud AI Apps, Remote MCP and Replay are never recorded",
    ] {
        #expect(OwnWindowRecording.settingsDetails.contains(part), "\(part)")
    }
}

@MainActor
@Test func recordingMoreStartsOffAndSavesOnlyItself() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-own-window-more-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try RecordingControl(dataDirectory: folder).write(RecordingState())
    let controller = AppController(control: RecordingControl(dataDirectory: folder))
    #expect(!controller.state.control.ownWindowsMore)
    try controller.perform(.recordMoreOwnWindows(true))
    var expected = RecordingState()
    expected.ownWindowsMore = true
    #expect(try controller.control.read() == expected)
    #expect(controller.state.control.ownWindows == .off)
    try controller.perform(.recordMoreOwnWindows(false))
    #expect(try controller.control.read() == RecordingState())
    #expect(
        OwnWindowMore.note.contains(
            "Approvals, Never Recorded, Cloud AI Apps, Remote MCP and deleted items"
        )
    )
}

@MainActor
@Test func recordingMoreAddsTheStatusPageButNotItsLiveLinesAsText() throws {
    let model = SearchPanelModel()
    let shown = settings(.diagnostics)
    shown.state.sourceLines = ["Screen text: 41 saved"]
    model.showSettings(shown, starting: false)
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9, more: true))
    #expect(view.title == "Settings: Status" && view.text.contains(shown.state.stateLine))
    #expect(view.needsMore)
    shown.state.sourceLines = ["Screen text: 42 saved"]
    #expect(OwnWindowScene.view(of: model, windowID: 9, more: true) == view)
}

@MainActor
@Test func recordingMoreNeverAddsApprovalsOrRemoteMCP() throws {
    let model = SearchPanelModel()
    let shown = settings(.cloudApps)
    shown.remote = ClosedRemote()
    model.showSettings(shown, starting: false)
    #expect(OwnWindowScene.view(of: model, windowID: 9, more: true) == nil)
    shown.openRemote()
    #expect(shown.page == .remoteMCP)
    #expect(OwnWindowScene.view(of: model, windowID: 9, more: true) == nil)
    for section in SettingsSection.allCases {
        model.showSettings(settings(section), starting: false)
        model.settings?.query = "grok"
        #expect(OwnWindowScene.view(of: model, windowID: 9, more: true) == nil)
        model.settings?.query = ""
        let off = OwnWindowScene.view(of: model, windowID: 9)
        #expect((off != nil) == OwnWindowScene.records(section, more: false))
        #expect(off?.needsMore != true)
    }
}

@MainActor
@Test func recordingMoreAddsTheHiddenPageWithTheAppsItNames() throws {
    let model = SearchPanelModel()
    let shown = settings(.hiddenApps)
    shown.hiddenApps = ShareFilter(bundleIDs: ["com.example.Vault"]).activeAppHides()
    #expect(shown.hiddenApps.count == 1)
    model.showSettings(shown, starting: false)
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
    let view = try #require(OwnWindowScene.view(of: model, windowID: 9, more: true))
    #expect(view.text.contains("com.example.Vault: Always"))
    #expect(view.needsMore)
    shown.hiddenApps = []
    #expect(OwnWindowScene.view(of: model, windowID: 9, more: true) != view)
}

@MainActor
@Test func theSceneFollowsTheWindowAndItsContentThroughTheRecorder() async throws {
    _ = NSApplication.shared
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let windows = OwnWindows()
    let recorder = OwnWindowRecorder(
        context: fixture.context,
        windows: windows,
        timing: OwnWindowRecorder.Timing(settle: 0.02, tick: 0.05)
    )
    try await recorder.start()
    var control = RecordingState()
    control.ownWindows = .whileMarking
    await recorder.apply(control)
    let panel = SearchPanelController()
    panel.present = { _ in }
    panel.frontmost = { nil }
    let scene = OwnWindowScene()
    var focused = true
    scene.isFocused = { _ in focused }
    scene.attach(to: panel)
    scene.recorder = recorder
    panel.show(search: nil, state: MenuState(), settings: settings(.recording)) { _ in true }
    defer { panel.dismiss() }
    let window = try #require(panel.window)
    let id = UInt32(window.windowNumber)
    func becomes(_ wanted: Bool) async throws -> Bool {
        for _ in 0..<400 {
            if windows.isApproved(id) == wanted { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(!windows.isApproved(id))
    scene.setMarking(true)
    #expect(try await becomes(true))
    panel.model?.settings?.section = .hiddenApps
    #expect(!windows.isApproved(id))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!windows.isApproved(id))
    panel.model?.settings?.section = .general
    #expect(try await becomes(true))
    panel.model?.settings?.section = .diagnostics
    #expect(!windows.isApproved(id))
    control.ownWindowsMore = true
    scene.follow(control)
    #expect(try await becomes(true))
    control.ownWindowsMore = false
    scene.follow(control)
    #expect(!windows.isApproved(id))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!windows.isApproved(id))
    panel.model?.settings?.section = .general
    #expect(try await becomes(true))
    focused = false
    scene.refresh()
    #expect(!windows.isApproved(id))
    focused = true
    scene.refresh()
    #expect(try await becomes(true))
    scene.setMarking(false)
    #expect(!windows.isApproved(id))
}

@MainActor
@Test func remoteMCPIsNeverRecordedNotEvenWhileItOpensOrCloses() async throws {
    _ = NSApplication.shared
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let windows = OwnWindows()
    let recorder = OwnWindowRecorder(
        context: fixture.context,
        windows: windows,
        timing: OwnWindowRecorder.Timing(settle: 0.01, tick: 0.02)
    )
    try await recorder.start()
    var control = RecordingState()
    control.ownWindows = .always
    await recorder.apply(control)
    let panel = SearchPanelController()
    panel.present = { _ in }
    panel.frontmost = { nil }
    let scene = OwnWindowScene()
    scene.isFocused = { _ in true }
    scene.attach(to: panel)
    scene.recorder = recorder
    let model = settings(.aiApps)
    model.remote = RemoteAccess(
        directory: fixture.context.dataDirectory,
        proposedHost: { "desk.example.ts.net" }
    )
    panel.show(search: nil, state: MenuState(), settings: model) { _ in true }
    defer { panel.dismiss() }
    var ids: Set<UInt32> = []
    func isRecording() -> Bool {
        if let window = panel.window { ids.insert(UInt32(window.windowNumber)) }
        return ids.contains { windows.isApproved($0) }
    }
    func begins() async throws -> Bool {
        for _ in 0..<2_000 {
            if isRecording() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
    #expect(try await begins())
    let title = "Settings: AI Apps on This Mac"
    for _ in 0..<4 {
        model.openRemote()
        #expect(model.page == .remoteMCP)
        #expect(!isRecording())
        #expect(panel.model.flatMap { OwnWindowScene.view(of: $0, windowID: 9) } == nil)
        for _ in 0..<20 {
            #expect(!isRecording())
            try await Task.sleep(for: .milliseconds(3))
        }
        model.closePage()
        for _ in 0..<20 {
            #expect(!isRecording())
            try await Task.sleep(for: .milliseconds(3))
        }
        model.section = .aiApps
        #expect(try await begins())
    }
    model.openRemote()
    model.closePage()
    model.openRemote()
    for _ in 0..<40 {
        #expect(!isRecording())
        try await Task.sleep(for: .milliseconds(3))
    }
    let saved = try fixture.context.database.moments
        .moments(from: .distantPast, to: .distantFuture)
    #expect(!saved.isEmpty && saved.allSatisfy { $0.windowTitle == title })
    #expect(saved.allSatisfy { !$0.text.contains("desk.example") })
}
