import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallApp

extension CaptureContext {
    func recordingPrivateWindows(_ recorded: Bool) -> CaptureContext {
        var config = config
        config.exclusions.recordsPrivateWindows = recorded
        return CaptureContext(
            config: config,
            hardware: hardware,
            database: database,
            mediaFiles: mediaFiles
        )
    }
}

@MainActor
struct MeetPrivateWindowsTests {
    private let meet = MeetingEndpoint(app: .meet, pid: 10)

    @MainActor
    private final class Fixture {
        let origin = ContinuousClock.Instant.now
        let start = Date(timeIntervalSince1970: 10_000)
        let panel: PanelSearchFixture
        var context: CaptureContext
        var second = 0
        var microphone = true
        var isRestarting = false
        var sounds = [String]()
        lazy var controller = MeetingController(
            preferences: [.meet: .ask, .zoom: .ask, .teams: .ask, .webex: .ask],
            eligible: { true },
            micAvailable: { [unowned self] in microphone && !isRestarting },
            micTurnedOff: { [unowned self] in !microphone },
            save: { _, _ in },
            addsSound: { [unowned self] in source(of: $0) != nil },
            leavesOutSound: { [unowned self] in
                MeetingAccess.leavesOutSound(of: $0.app, in: context.exclusions.current)
            },
            renew: { [unowned self] endpoint, continuing in
                guard source(of: endpoint) != nil else { return false }
                sounds.append(continuing ? "keep" : "start")
                return true
            },
            endAudio: {},
            now: { [unowned self] in start.addingTimeInterval(Double(second)) },
            clock: { [unowned self] in origin.advanced(by: .seconds(second)) },
            schedulesChecks: false
        )

        init(privateWindows: Bool) throws {
            panel = try PanelSearchFixture()
            context = panel.context.recordingPrivateWindows(privateWindows)
            let settings = context.dataDirectory.appendingPathComponent("config.json")
            try Data("{}".utf8).write(to: settings)
        }

        func setPrivateWindows(_ recorded: Bool) {
            context = context.recordingPrivateWindows(recorded)
        }

        func source(of endpoint: MeetingEndpoint) -> String? {
            MeetingAccess.soundSource(
                of: endpoint,
                bundleID: endpoint.app.bundleID ?? "com.google.Chrome",
                in: context
            )
        }

        func see(_ signal: MeetingSignal, times: Int = 1) throws {
            for _ in 0..<times {
                second += 1
                let check = try #require(controller.beginCheck())
                controller.complete(check, signal: signal)
            }
        }

        func accept() throws {
            controller.respond(to: try #require(controller.status.offer), accept: true)
        }

        var menu: String {
            var state = MenuState()
            state.isDatabaseOpen = true
            state.lastTick = .recording
            state.meeting = controller.status
            return String(describing: MenuModel.entries(for: state))
        }

        func reviewSource() throws -> String {
            let review = try #require(controller.status.previous)
            let range = try #require(MeetingNotesRange(start: review.start, end: review.end))
            return MeetingNotesModel(
                context: context,
                range: range,
                app: review.app,
                microphoneOnly: review.microphoneOnly,
                soundLost: review.soundLost,
                canAccess: { true }
            ).source
        }
    }

    @Test func leftOutPrivateWindowsMeanOnlyTheMicrophoneFromTheStart() throws {
        let fixture = try Fixture(privateWindows: false)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        let offer = try #require(controller.status.offer)
        #expect(!offer.addsSound)
        #expect(offer.explanation.contains("Google Meet’s sound stays off"))
        #expect(offer.explanation.contains("leave out the sound of private windows"))
        #expect(offer.explanation.contains("your microphone can hear them"))
        #expect(offer.explanation.contains("Get everyone’s consent first"))
        #expect(!offer.explanation.contains("Screen Recording"))
        #expect(!offer.explanation.contains("every tab"))
        #expect(fixture.menu.contains("Use My Microphone Only"))
        #expect(!fixture.menu.contains("Record All Browser Sound During Call"))
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 3)
        #expect(fixture.sounds.isEmpty)
        #expect(fixture.menu.contains("Google Meet · Microphone notes"))
        #expect(!fixture.menu.contains("Recording all browser sound"))
        try fixture.see(.none)
        let review = try #require(controller.status.previous)
        #expect(review.microphoneOnly)
        #expect(!review.soundLost)
        #expect(
            try fixture.reviewSource().hasPrefix(
                "Microphone only. Google Meet’s sound wasn’t added"
            )
        )
    }

    @Test func allowedPrivateWindowsKeepTheBrowserSound() throws {
        let fixture = try Fixture(privateWindows: true)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        let offer = try #require(controller.status.offer)
        #expect(offer.addsSound)
        #expect(offer.explanation.contains("sound from every tab in this browser"))
        #expect(offer.explanation.contains("Private windows are included"))
        #expect(fixture.menu.contains("Record All Browser Sound During Call"))
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 3)
        #expect(fixture.sounds == ["start", "keep", "keep"])
        #expect(fixture.menu.contains("Google Meet · Recording all browser sound"))
        try fixture.see(.none)
        #expect(try #require(controller.status.previous).microphoneOnly == false)
        #expect(try fixture.reviewSource().contains("sound from every tab in the browser"))
    }

    @Test func leavingThemOutDuringACallStopsTheSoundForGood() throws {
        let fixture = try Fixture(privateWindows: true)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 2)
        fixture.setPrivateWindows(false)
        try fixture.see(.confirmed(meet))
        #expect(fixture.sounds == ["start", "keep"])
        #expect(controller.status.active == meet)
        #expect(fixture.menu.contains("Google Meet · Call sound stopped"))
        fixture.setPrivateWindows(true)
        try fixture.see(.confirmed(meet), times: 5)
        #expect(fixture.sounds == ["start", "keep"])
        #expect(fixture.menu.contains("Google Meet · Call sound stopped"))
        try fixture.see(.none)
        #expect(try #require(controller.status.previous).soundLost)
    }

    @Test(arguments: [false, true])
    func allowingThemAfterTheOfferNeverStartsTheSound(accepted: Bool) throws {
        let fixture = try Fixture(privateWindows: false)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        if accepted {
            try fixture.accept()
            try fixture.see(.confirmed(meet))
            fixture.setPrivateWindows(true)
        } else {
            fixture.setPrivateWindows(true)
            try fixture.see(.confirmed(meet))
            #expect(controller.status.offer?.addsSound == false)
            #expect(fixture.menu.contains("Use My Microphone Only"))
            try fixture.accept()
        }
        try fixture.see(.confirmed(meet), times: 5)
        #expect(fixture.sounds.isEmpty)
        #expect(fixture.menu.contains("Google Meet · Microphone notes"))
        try fixture.see(.none)
        #expect(try #require(controller.status.previous).microphoneOnly)
        try fixture.see(.confirmed(meet))
        #expect(controller.status.offer?.addsSound == true)
    }

    @Test func leavingThemOutReplacesAnOpenOfferThatPromisedSound() throws {
        let fixture = try Fixture(privateWindows: true)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        let old = try #require(controller.status.offer)
        #expect(old.addsSound)
        fixture.setPrivateWindows(false)
        try fixture.see(.confirmed(meet))
        let new = try #require(controller.status.offer)
        #expect(new.id != old.id)
        #expect(!new.addsSound)
        #expect(new.explanation.contains("leave out the sound of private windows"))
        controller.respond(to: old, accept: true)
        #expect(controller.status.offer == new)
        #expect(controller.status.active == nil)
        try fixture.see(.confirmed(meet), times: 23)
        #expect(controller.status.offer == new)
        try fixture.see(.confirmed(meet), times: 3)
        #expect(controller.status.offer == nil)
    }

    @Test func leavingThemOutJustBeforeTheYesKeepsTheSoundOff() throws {
        let fixture = try Fixture(privateWindows: true)
        defer { fixture.panel.clean() }
        try fixture.see(.confirmed(meet))
        fixture.setPrivateWindows(false)
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 3)
        #expect(fixture.sounds.isEmpty)
        #expect(fixture.menu.contains("Google Meet · Microphone notes"))
        try fixture.see(.none)
        #expect(try #require(fixture.controller.status.previous).microphoneOnly)
    }

    enum Gap: CaseIterable, Sendable {
        case unclear, restart, restartRightAfterTheYes
    }

    @Test(arguments: Gap.allCases)
    func aGapInMicrophoneNotesAsksAgain(_ gap: Gap) throws {
        let fixture = try Fixture(privateWindows: false)
        defer { fixture.panel.clean() }
        let controller = fixture.controller
        try fixture.see(.confirmed(meet))
        let first = try #require(controller.status.offer)
        try fixture.accept()
        if gap != .restartRightAfterTheYes {
            try fixture.see(.confirmed(meet), times: 3)
            #expect(controller.status.active == meet)
        }
        fixture.isRestarting = gap != .unclear
        try fixture.see(gap == .unclear ? .uncertain : .confirmed(meet))
        #expect(controller.status.active == nil)
        #expect(controller.status.notice != .audioStopped)
        fixture.isRestarting = false
        try fixture.see(.confirmed(meet))
        let second = try #require(controller.status.offer)
        #expect(second.id != first.id)
        #expect(!second.addsSound)
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 3)
        #expect(controller.status.active == meet)
        #expect(fixture.sounds.isEmpty)
        try fixture.see(.none)
        #expect(try #require(controller.status.previous).microphoneOnly)
    }

    @Test func aGapAfterTheSoundStoppedDoesNotAskAgain() throws {
        let fixture = try Fixture(privateWindows: true)
        defer { fixture.panel.clean() }
        try fixture.see(.confirmed(meet))
        try fixture.accept()
        try fixture.see(.confirmed(meet), times: 2)
        fixture.setPrivateWindows(false)
        try fixture.see(.confirmed(meet))
        try fixture.see(.uncertain)
        try fixture.see(.confirmed(meet), times: 3)
        #expect(fixture.controller.status.offer == nil)
    }

    @Test func withoutAMicrophoneThereIsNoOfferUnlessSoundCanBeRecorded() throws {
        let fixture = try Fixture(privateWindows: false)
        defer { fixture.panel.clean() }
        fixture.microphone = false
        try fixture.see(.confirmed(meet), times: 3)
        #expect(fixture.controller.status.offer == nil)
        fixture.microphone = true
        try fixture.see(.confirmed(meet))
        #expect(fixture.controller.status.offer?.addsSound == false)
        fixture.microphone = false
        try fixture.see(.confirmed(meet))
        #expect(fixture.controller.status.offer == nil)

        let allowed = try Fixture(privateWindows: true)
        defer { allowed.panel.clean() }
        allowed.microphone = false
        try allowed.see(.confirmed(meet))
        #expect(allowed.controller.status.offer?.addsSound == true)
        allowed.setPrivateWindows(false)
        try allowed.see(.confirmed(meet))
        #expect(allowed.controller.status.offer == nil)
    }

    @Test(arguments: [MeetingApp.zoom, .teams, .webex], [false, true])
    func otherAppsKeepTheirSound(app: MeetingApp, privateWindows: Bool) throws {
        let fixture = try Fixture(privateWindows: privateWindows)
        defer { fixture.panel.clean() }
        let call = MeetingEndpoint(app: app, pid: 7)
        try fixture.see(.confirmed(call))
        let offer = try #require(fixture.controller.status.offer)
        #expect(offer.addsSound && !offer.privateWindowsLeftOut)
        #expect(offer.menuTitle == "Allow This App’s Audio During Call")
        #expect(
            offer.explanation
                == MeetingOffer(id: UUID(), endpoint: call).explanation
        )
        try fixture.accept()
        try fixture.see(.confirmed(call))
        fixture.setPrivateWindows(!privateWindows)
        try fixture.see(.confirmed(call), times: 2)
        #expect(fixture.sounds == ["start", "keep", "keep"])
        #expect(fixture.menu.contains("\(app.displayName) · Meeting notes"))
        try fixture.see(.none)
        #expect(try #require(fixture.controller.status.previous).microphoneOnly == false)
    }

    @Test func settingsSayWhenOnlyTheMicrophoneIsUsed() {
        let note = MeetingSettings.soundNote
        #expect(
            note.contains(
                "If your settings leave out the sound of private windows, its notes use only your microphone"
            )
        )
        #expect(note.contains("private windows too"))
    }
}
