import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import Testing

@testable import RecallApp

@MainActor
private struct PictureRig {
    let fixture: TimelineFixture
    let line: SearchItem

    init(apps: [String]?, config: [String: Any] = [:]) async throws {
        fixture = try TimelineFixture()
        _ = try fixture.moment(18, updated: 30)
        let movie = try await fixture.movie(20.5, first: 0xFFFF_0000, second: 0xFF00_00FF)
        line = try fixture.speech(21, length: 3)
        if let apps {
            let start = fixture.start.addingTimeInterval(20.5)
            let visible = VisibleApps(bundleIDs: apps, browserWindows: 0)
            func slot(_ from: TimeInterval, _ to: TimeInterval, _ offset: Int) -> CoverageSlot {
                CoverageSlot(
                    start: start.addingTimeInterval(from),
                    end: start.addingTimeInterval(to),
                    state: .fresh(offsetMilliseconds: offset, source: .stream),
                    apps: visible
                )
            }
            try CoverageWriter(
                database: fixture.context.database,
                files: fixture.context.mediaFiles
            ).attest(
                movie,
                evidence: SegmentEvidence(
                    session: CaptureSessionID(),
                    slots: [slot(0, 0.75, 0), slot(0.75, 1.5, 750)],
                    attribution: .captureFilter,
                    rules: RecordedRules(
                        .defaults,
                        checks: BrowserDetection.checks(fixture.context.config)
                    )
                )
            )
        }
        if !config.isEmpty { try write(config) }
    }

    var now: Date { fixture.start.addingTimeInterval(60) }

    func write(_ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config).write(
            to: fixture.context.dataDirectory.appendingPathComponent("config.json"),
            options: .atomic
        )
    }

    func results(in model: SearchPanelModel) -> SearchPictures {
        model.access = { true }
        model.accept(SearchResponse(items: [line], mode: .keyword), for: model.request)
        return model.showPictures(from: fixture.context)
    }

    func allows(_ model: SearchPanelModel) throws -> Bool {
        let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
        return try OwnWindowReview(context: fixture.context).allows(view, now: now)
    }

    func deletePicture() throws {
        _ = try fixture.context.database.deleteRecords(
            from: fixture.start.addingTimeInterval(20.4),
            to: fixture.start.addingTimeInterval(20.9)
        )
    }
}

private let notes = "test.Notes"
private let vault = "test.Vault"

@MainActor
struct OwnWindowPicturesTests {
    @Test(
        .timeLimit(.minutes(1)),
        arguments: ["shared", "hidden", "excluded", "unproven", "deleted"]
    )
    func aResultWithAPictureIsRecordedOnlyWhenItsPictureMayBe(_ kind: String) async throws {
        let rules: [String: [String: Any]] = [
            "hidden": ["claudeHiddenBundleIDs": [vault]],
            "excluded": ["excludedBundleIDs": [vault]],
        ]
        let rig = try await PictureRig(
            apps: kind == "unproven" ? nil : rules[kind] == nil ? [notes] : [notes, vault],
            config: rules[kind] ?? [:]
        )
        defer { rig.fixture.clean() }
        let model = SearchPanelModel()
        let pictures = rig.results(in: model)
        #expect(try rig.allows(model))

        pictures.want([rig.line])
        await pictures.settled()
        #expect(pictures.image(for: rig.line) != nil)
        pictures.show([rig.line])
        #expect(pictures.frames.count == 1)
        if kind == "deleted" {
            #expect(try rig.allows(model))
            try rig.deletePicture()
        }
        #expect(try rig.allows(model) == (kind == "shared"))

        pictures.show([])
        #expect(try rig.allows(model))
    }

    @Test(.timeLimit(.minutes(1)))
    func resultsAreRecordedWhileAPictureLoadsWithOnlyThePicturesDrawn() async throws {
        let rig = try await PictureRig(apps: [notes])
        defer { rig.fixture.clean() }
        let model = SearchPanelModel()
        let pictures = rig.results(in: model)
        var changes = 0
        let watching = model.picturesChange.sink { changes += 1 }
        defer { watching.cancel() }
        #expect(!OwnWindowScene.waits(for: model))
        pictures.want([rig.line])
        #expect(changes == 1 && !OwnWindowScene.waits(for: model))
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.frames.isEmpty == true)
        await pictures.settled()
        #expect(changes == 2 && !OwnWindowScene.waits(for: model))
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.frames.isEmpty == true)
        pictures.show([rig.line])
        #expect(changes == 3)
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.frames.count == 1)
        pictures.show([rig.line])
        #expect(changes == 3)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aPictureOnAListForEarlierLettersIsStillChecked(_ hidden: Bool) async throws {
        let rig = try await PictureRig(
            apps: [notes, vault],
            config: hidden ? ["claudeHiddenBundleIDs": [vault]] : [:]
        )
        defer { rig.fixture.clean() }
        let model = SearchPanelModel()
        model.request.query = "ledg"
        let pictures = rig.results(in: model)
        model.request.query = "ledger"
        #expect(model.loading && !model.searching)
        #expect(try rig.allows(model))

        pictures.want([rig.line])
        await pictures.settled()
        pictures.show([rig.line])
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.frames.count == 1)
        #expect(try rig.allows(model) == !hidden)
    }

    @Test func olderResultsStayOutWhileTheNextSearchRuns() throws {
        let fixture = try TimelineFixture()
        defer { fixture.clean() }
        let model = SearchPanelModel()
        #expect(OwnWindowScene.view(of: model, windowID: 9) != nil)
        model.accept(
            SearchResponse(items: [try fixture.moment(0)], mode: .keyword),
            for: model.request
        )
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.moments.count == 1)
        model.request.query = "next"
        #expect(model.loading && !model.items.isEmpty)
        #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
        #expect(OwnWindowScene.waits(for: model))
        model.accept(SearchResponse(items: [], mode: .keyword), for: model.request)
        #expect(!OwnWindowScene.waits(for: model))
        #expect(OwnWindowScene.view(of: model, windowID: 9)?.moments.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["shared", "hidden", "excluded", "deleted"])
    func aTimelineAroundAResultAnswersForEveryMomentItShows(_ kind: String) async throws {
        let fixture = try TimelineFixture()
        defer { fixture.clean() }
        let chosen = try fixture.moment(0, updated: 3)
        let beside = try fixture.moment(60, updated: 63, app: "Vault")
        let rules: [String: [String: Any]] = [
            "hidden": ["claudeHiddenBundleIDs": [vault]],
            "excluded": ["excludedBundleIDs": [vault]],
        ]
        if let rule = rules[kind] {
            try JSONSerialization.data(withJSONObject: rule).write(
                to: fixture.context.dataDirectory.appendingPathComponent("config.json"),
                options: .atomic
            )
        }
        let model = SearchPanelModel()
        let player = TickScript().player(SilentSounds())
        defer { player.stop() }
        model.showMoment(chosen, player: player)
        #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
        #expect(OwnWindowScene.waits(for: model))
        await player.load(items: [chosen], context: fixture.context)
        await player.settled()
        #expect(!OwnWindowScene.waits(for: model))
        let view = try #require(OwnWindowScene.view(of: model, windowID: 9))
        let shown = Set(view.moments.map(\.id))
        #expect(shown.count == 2)
        guard case .screen(let other) = beside.source else { return }
        #expect(shown.contains(other.id))
        if kind == "deleted" {
            _ = try fixture.context.database.deleteRecords(
                from: fixture.start.addingTimeInterval(59),
                to: fixture.start.addingTimeInterval(64)
            )
        }
        let allowed = try OwnWindowReview(context: fixture.context)
            .allows(view, now: fixture.start.addingTimeInterval(200))
        #expect(allowed == (kind == "shared"))
    }

    @Test(.timeLimit(.minutes(1)))
    func theListReportsThePictureOfEveryRowItDraws() async throws {
        let rig = try await PictureRig(apps: [notes])
        defer { rig.fixture.clean() }
        let model = SearchPanelModel()
        let pictures = rig.results(in: model)
        let rest = (1...40).map { index in
            SearchItem(
                source: .screen(
                    Moment(
                        timestamp: rig.fixture.start.addingTimeInterval(-Double(index)),
                        appName: "Notes",
                        bundleID: notes,
                        windowTitle: "Row \(index)",
                        text: "Row \(index)",
                        source: .accessibility
                    )
                ),
                snippet: "Row \(index)",
                score: 1,
                foundBy: [.keyword]
            )
        }
        model.accept(
            SearchResponse(items: [rig.line] + rest, mode: .keyword),
            for: model.request
        )
        let scroll = SearchResultsScrollView(marks: model.marks)
        scroll.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        scroll.rows.pictures = pictures
        scroll.rows.update(query: "", cursor: 0, completed: model.completed)
        await pictures.settled()
        #expect(pictures.image(for: rig.line) != nil && pictures.frames.count == 1)
        let clip = scroll.contentView
        clip.setBoundsOrigin(NSPoint(x: 0, y: scroll.rows.layout.stride * 20))
        scroll.reflectScrolledClipView(clip)
        scroll.rows.viewportChanged()
        #expect(pictures.frames.isEmpty)
        clip.setBoundsOrigin(.zero)
        scroll.reflectScrolledClipView(clip)
        scroll.rows.viewportChanged()
        #expect(pictures.frames.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], [true, false])
    func theRecorderStopsBeforeAPictureAppearsAndChecksItFirst(
        hidden: Bool,
        startsOff: Bool
    ) async throws {
        _ = NSApplication.shared
        let rig = try await PictureRig(
            apps: hidden ? [notes, vault] : [notes],
            config: ["claudeHiddenBundleIDs": [vault]]
        )
        defer { rig.fixture.clean() }
        let now = rig.now
        let windows = OwnWindows()
        let recorder = OwnWindowRecorder(
            context: rig.fixture.context,
            windows: windows,
            timing: OwnWindowRecorder.Timing(settle: 0.02, tick: 0.05),
            now: { now }
        )
        try await recorder.start()
        var control = RecordingState()
        control.ownWindows = startsOff ? .off : .always
        await recorder.apply(control)
        let panel = SearchPanelController()
        panel.present = { _ in }
        panel.frontmost = { nil }
        let scene = OwnWindowScene()
        scene.isFocused = { _ in true }
        scene.attach(to: panel)
        scene.recorder = recorder
        scene.follow(control)
        panel.show(search: nil, state: MenuState()) { _ in true }
        defer { panel.dismiss() }
        let model = try #require(panel.model)
        let id = UInt32(try #require(panel.window).windowNumber)
        func becomes(_ wanted: Bool) async throws -> Bool {
            for _ in 0..<600 {
                if windows.isApproved(id) == wanted { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
        let pictures = rig.results(in: model)
        if !startsOff { #expect(try await becomes(true)) }

        pictures.want([rig.line])
        #expect(!windows.isApproved(id))
        await pictures.settled()
        pictures.show([rig.line])
        #expect(!windows.isApproved(id))
        if startsOff {
            control.ownWindows = .always
            await recorder.apply(control)
            for _ in 0..<20 {
                #expect(!hidden || !windows.isApproved(id))
                try await Task.sleep(for: .milliseconds(5))
            }
            scene.follow(control)
        }
        if hidden {
            for _ in 0..<40 {
                #expect(!windows.isApproved(id))
                try await Task.sleep(for: .milliseconds(5))
            }
        } else {
            #expect(try await becomes(true))
            try rig.deletePicture()
            #expect(try await becomes(false))
        }
        await recorder.stop()
    }
}
