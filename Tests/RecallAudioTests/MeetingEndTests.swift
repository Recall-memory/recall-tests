import Foundation
import RecallCore
import Testing
import os

@testable import RecallAudio
@testable import RecallStorage

private struct WordsOnly: SpeechCheck {
    func verdict(on samples: [Float]) async -> SpeechVerdict {
        samples.allSatisfy { $0 == 0.5 || $0 == 0 } ? .noSpeech : .speech
    }
}

private struct EndingCall {
    let app: ListedApp
    let isBrowser: Bool
    let waitsByItself: Bool
    let next = ListedApp(processID: 20, bundleID: "com.example.other-meeting")
    let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
    let survey = FakeSurvey(AudioSilence(bundleIDs: []))
    let windows = FakeWindowEvents()
    let deadline = TestTimer()
    let sourceDeadline = TestTimer()
    let control = OSAllocatedUnfairLock(initialState: RecordingState())
    let epoch = OSAllocatedUnfairLock<Int?>(initialState: 0)
    let onControl = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let reports = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    let logged = OSAllocatedUnfairLock<[String]>(initialState: [])
    let handler = CollectingHandler()
    let context: CaptureContext
    let source: FakeSystemAudioSource
    let input: SystemAudioInput
    let recorder: AudioRecorder

    init(
        app bundleID: String = "com.example.meeting",
        isBrowser: Bool = false,
        waitsByItself: Bool = false,
        handler other: (any AudioChunkHandler)? = nil,
        context: CaptureContext? = nil,
        busyRetry: BusyRetry = .standard,
        refuses: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false }
    ) throws {
        let app = ListedApp(processID: 10, bundleID: bundleID)
        self.app = app
        self.isBrowser = isBrowser
        self.waitsByItself = waitsByItself
        let (clock, survey, control, epoch) = (clock, survey, control, epoch)
        let (onControl, logged) = (onControl, logged)
        let (deadline, sourceDeadline) = (deadline, sourceDeadline)
        let source = FakeSystemAudioSource(apps: [app, next], heard: { clock.heard(at: $0) })
        self.source = source
        self.context = try context ?? makeTestContext()
        input = SystemAudioInput(
            silencedApps: {
                isBrowser
                    ? AudioSilence(bundleIDs: [], everything: true) : await survey.answer()
            },
            silencedAppsInBrowserCall: { _, _ in await survey.answer() },
            source: source,
            audioEpoch: { epoch.withLock { $0 } },
            savedControl: {
                onControl.withLock { $0 }?()
                return control.withLock { $0 }
            },
            windowEvents: windows,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: SurveyDeadline(sleep: { _ in await deadline.wait() }),
            sourceDeadline: SurveyDeadline(sleep: { _ in await sourceDeadline.wait() }),
            ledger: AudioHoldLedger(write: { _ in }),
            logSurvey: { line in logged.withLock { $0.append(line) } }
        )
        recorder = AudioRecorder(
            context: self.context,
            chunkHandler: other ?? handler,
            inputs: [.system: input],
            options: AudioRecorderOptions(streams: [.system]),
            timing: .fast,
            workFolder: self.context.dataDirectory.appendingPathComponent("work"),
            watchesSleep: false,
            speechCheck: WordsOnly(),
            busyRetry: busyRetry,
            refuses: refuses,
            savedControl: { control.withLock { $0 } },
            now: { clock.instant },
            recentClips: RecentClips(wallClock: { clock.now })
        )
    }

    var privateBrowser: AudioSilence {
        AudioSilence(
            bundleIDs: [],
            whilePlaying: [
                PlaybackSilence(
                    processID: app.processID,
                    bundleID: app.bundleID,
                    name: "Stand-in",
                    situation: "has a private window",
                    fallback: "a private window in Stand-in"
                )
            ]
        )
    }

    func at(_ seconds: Double) -> Date { clock.wall(at: seconds) }

    func confirm(at second: Int, continuing: Bool = true) {
        clock.set(at(Double(second)))
        recorder.updateMeetingAudio(
            bundleID: app.bundleID,
            pid: app.processID,
            continuing: continuing,
            includingPrivateWindows: isBrowser,
            mayWait: waitsByItself
        )
    }

    func isUnclear(at second: Int) -> Bool {
        clock.set(at(Double(second)))
        return recorder.waitUnclearMeeting(bundleID: app.bundleID, pid: app.processID)
    }

    func begin() async throws {
        input.meeting.useManual(false)
        confirm(at: 0, continuing: false)
        try await recorder.start()
        try #require(await startsRecording())
    }

    private var acceptsSound: Bool {
        input.lock.withLock {
            input.appliedFilter == .only(app) && input.filterTask == nil
        }
    }

    func startsRecording() async -> Bool {
        await eventually(within: 60) {
            guard acceptsSound else { return false }
            return await recorder.statusLine().hasPrefix("system recording")
        }
    }

    func talk(
        _ seconds: Double = 3.7,
        from start: Double = 10,
        quiet: Double = 0,
        lastSurvey: Double = 13,
        closing: [Float] = []
    ) async throws {
        input.meeting.useManual(false)
        confirm(at: 0, continuing: false)
        try await recorder.start()
        try #require(await startsRecording())
        for second in 1...14 {
            confirm(at: second)
            if second == Int(start) {
                source.push(
                    TestAudio.syllables(seconds: seconds) + TestAudio.silence(seconds: quiet),
                    startingAt: at(start)
                )
            }
            if Double(second) == lastSurvey { await input.refreshFilter() }
        }
        source.push(closing, startingAt: at(14.2))
        if lastSurvey > 14 {
            clock.set(at(lastSurvey))
            await input.refreshFilter()
        }
        clock.set(at(15))
    }

    func speak(afterStartingAt start: Int) async throws {
        for second in 1...6 {
            confirm(at: start + second)
            if second == 2 {
                source.push(
                    TestAudio.syllables(seconds: 3.7),
                    startingAt: at(Double(start + second))
                )
            }
            if second == 5 { await input.refreshFilter() }
        }
        clock.set(at(Double(start + 7)))
    }

    func hangUp() {
        let reports = reports
        recorder.finishMeetingAudio { complete in reports.withLock { $0.append(complete) } }
    }

    func report(_ count: Int = 1) async -> Bool? {
        guard await eventually(within: 60, { reports.withLock { $0.count } >= count }) else {
            return nil
        }
        return reports.withLock { $0.last }
    }

    func saved() throws -> [AudioSegment] {
        try context.database.audioSegments.segments(from: .distantPast, to: .distantFuture)
    }

    func files() throws -> Int {
        MediaSweep.files(under: try context.mediaFiles.store().folder.root).count
    }

    func close() async {
        survey.stopHanging()
        source.finishStarts()
        deadline.releaseAll()
        sourceDeadline.setFiresAtOnce(true)
        sourceDeadline.releaseAll()
        await recorder.stop()
        await recorder.waitForChunkHandler()
        try? FileManager.default.removeItem(at: context.dataDirectory)
    }
}

struct CallStopTests {
    enum Cause: CaseIterable, Sendable {
        case notRunning, runningChanged, notShared, withoutID, changed, twice
        case everySound, window, excluded, noPermission

        var line: String {
            switch self {
            case .notRunning: "the call app is not in the list of running apps"
            case .runningChanged: "the running app has a different ID or is listed twice"
            case .notShared: "the call app is not in the screen recording list"
            case .withoutID: "the call app has no ID in the screen recording list"
            case .changed: "the call app has a different ID in the screen recording list"
            case .twice: "the call app is twice in the screen recording list"
            case .everySound:
                "a privacy check muted every sound; unreadable window, 600x400, layer 0"
            case .window:
                "a privacy check muted the call app; private window, 500x500, layer 0"
            case .excluded: "the call app is excluded"
            case .noPermission: "Screen Recording is not allowed"
            }
        }
    }

    private func stops(_ call: EndingCall) -> [String] {
        call.logged.withLock { $0.filter { $0.hasPrefix("call sound stopped") } }
    }

    private func looks(_ call: EndingCall) -> [String] {
        call.logged.withLock { $0.filter { $0.hasPrefix("call app looked up again") } }
    }

    @Test(arguments: Cause.allCases)
    func aCallThatStopsSaysWhyOnceInFixedWords(_ cause: Cause) async throws {
        let call = try EndingCall()
        try await call.talk()
        let other = ListedApp(processID: call.app.processID, bundleID: "com.example.new")
        let nameless = ListedApp(processID: call.app.processID, bundleID: "")
        func list(_ apps: [ListedApp]) { call.source.answerNext([apps, apps]) }
        var silence = AudioSilence(bundleIDs: [])
        switch cause {
        case .notRunning: call.source.setApps([call.next])
        case .runningChanged: call.source.setApps([other, call.next])
        case .notShared: list([call.next])
        case .withoutID: list([nameless, call.next])
        case .changed: list([other, call.next])
        case .twice: list([call.app, other])
        case .everySound:
            silence = call.privateBrowser
            silence.everything = true
        case .window: silence = call.privateBrowser
        case .excluded: silence.bundleIDs = [call.app.bundleID]
        case .noPermission: call.source.setPermission(.missing("Screen Recording"))
        }
        silence.findings = [
            call.app.bundleID: ["private window, 500x500, layer 0"],
            "com.example.browser": ["unreadable window, 600x400, layer 0"],
        ]
        call.survey.set(silence)
        await call.input.refreshFilter()
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(stops(call) == ["call sound stopped: " + cause.line])
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
    }

    @Test func aStopNamesEightWindowsAndCountsTheRest() async throws {
        let call = try EndingCall()
        try await call.talk()
        var silence = AudioSilence(bundleIDs: [], everything: true)
        silence.findings = [
            "com.example.browser": (1...9).map { "unreadable window, \($0)x5" },
            "com.example.other": ["private window, 7x7"],
        ]
        call.survey.set(silence)
        await call.input.refreshFilter()
        let shown = ["private window, 7x7"] + (1...7).map { "unreadable window, \($0)x5" }
        #expect(
            stops(call) == [
                "call sound stopped: a privacy check muted every sound; "
                    + shown.joined(separator: "; ") + "; 2 more"
            ]
        )
        await call.close()
    }

    @Test func aFailedLastCheckSaysSo() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.source.setListingFails(true)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(
            stops(call) == ["call sound stopped: the privacy check failed or took too long"]
        )
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    enum Slip: CaseIterable, Sendable {
        case missing, withoutID, changed, twice, empty

        var reason: String {
            switch self {
            case .missing, .empty: "the call app is not in the screen recording list"
            case .withoutID: "the call app has no ID in the screen recording list"
            case .changed: "the call app has a different ID in the screen recording list"
            case .twice: "the call app is twice in the screen recording list"
            }
        }

        fileprivate func list(for call: EndingCall) -> [ListedApp] {
            let other = ListedApp(processID: call.app.processID, bundleID: "com.example.new")
            return switch self {
            case .missing: [call.next]
            case .withoutID: [ListedApp(processID: call.app.processID, bundleID: ""), call.next]
            case .changed: [other, call.next]
            case .twice: [call.app, other]
            case .empty: []
            }
        }
    }

    @Test(arguments: Slip.allCases, [false, true])
    func oneWrongListDoesNotEndTheCall(_ slip: Slip, atTheEnd: Bool) async throws {
        let call = try EndingCall()
        try await call.talk()
        let before = call.source.listingCount
        call.source.answerNext([slip.list(for: call)])
        if !atTheEnd {
            await call.input.refreshFilter()
            #expect(call.source.listingCount == before + 2)
            #expect(call.input.meeting.approvedApp == call.app)
        }
        call.hangUp()
        #expect(await call.report() == true)
        #expect(call.source.listingCount == before + (atTheEnd ? 2 : 3))
        #expect(stops(call).isEmpty)
        #expect(looks(call) == ["call app looked up again: " + slip.reason])
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test(arguments: Slip.allCases)
    func aSecondWrongListEndsTheCall(_ slip: Slip) async throws {
        let call = try EndingCall()
        try await call.talk()
        let before = call.source.listingCount
        call.source.answerNext([[call.next], slip.list(for: call)])
        await call.input.refreshFilter()
        #expect(looks(call) == ["call app looked up again: " + Slip.missing.reason])
        #expect(stops(call) == ["call sound stopped: " + slip.reason])
        #expect(call.source.listingCount == before + 2)
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
    }

    enum Interruption: CaseIterable, Sendable {
        case pause, lock, permission
    }

    @Test(arguments: Interruption.allCases)
    func anInterruptionDuringTheSecondLookStopsTheCall(_ kind: Interruption) async throws {
        let call = try EndingCall()
        try await call.talk()
        let (input, source, epoch) = (call.input, call.source, call.epoch)
        let before = source.listingCount
        call.source.answerNext([[call.next]])
        call.source.onEachListing { count in
            guard count == before + 2 else { return }
            switch kind {
            case .pause: input.meeting.setSuspended(true, discarding: true)
            case .lock: epoch.withLock { $0 = nil }
            case .permission: source.setPermission(.missing("Screen Recording"))
            }
        }
        await call.input.refreshFilter()
        #expect(call.source.listingCount == before + 2)
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func aPrivateWindowOpenedDuringTheSecondLookStopsTheCall() async throws {
        let call = try EndingCall()
        try await call.talk()
        let (survey, before) = (call.survey, call.source.listingCount)
        let opened = call.privateBrowser
        call.source.answerNext([[call.next]])
        call.source.onEachListing { count in
            if count == before + 2 { survey.set(opened) }
        }
        await call.input.refreshFilter()
        #expect(call.source.listingCount == before + 2)
        #expect(looks(call).count == 1)
        #expect(stops(call) == ["call sound stopped: a privacy check muted the call app"])
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func aPrivateWindowIsNeverGivenASecondLook() async throws {
        let call = try EndingCall()
        try await call.talk()
        let before = call.source.listingCount
        call.survey.set(call.privateBrowser)
        await call.input.refreshFilter()
        #expect(call.source.listingCount == before + 1)
        #expect(looks(call).isEmpty)
        #expect(call.input.meeting.approvedApp == nil)
        call.survey.set(AudioSilence(bundleIDs: []))
        await call.input.refreshFilter()
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    enum Miss: CaseIterable, Sendable {
        case callBrowser, everySound

        fileprivate func silence(for call: EndingCall) -> AudioSilence {
            var silence = AudioSilence(bundleIDs: [])
            switch self {
            case .callBrowser:
                silence = call.privateBrowser
                silence.whilePlaying[0].situation = "has a window that could not be read"
                silence.unreadOnly = [call.app.bundleID]
                silence.findings = [call.app.bundleID: ["unreadable window, 600x400, layer 0"]]
            case .everySound:
                silence.everything = true
                silence.everySoundUnreadOnly = true
                silence.unreadOnly = ["com.example.browser"]
                silence.findings = ["com.example.browser": ["unreadable window, 600x400, layer 0"]]
            }
            return silence
        }

        var stop: String {
            switch self {
            case .callBrowser:
                "call sound stopped: a privacy check muted the call app; "
                    + "unreadable window, 600x400, layer 0"
            case .everySound:
                "call sound stopped: a privacy check muted every sound; "
                    + "unreadable window, 600x400, layer 0"
            }
        }
    }

    private func windowLooks(_ call: EndingCall) -> Int {
        call.logged.withLock { $0.filter { $0 == "unreadable window looked up again" }.count }
    }

    @Test(arguments: Miss.allCases, [false, true])
    func oneUnreadableWindowDoesNotEndTheCall(_ miss: Miss, atTheEnd: Bool) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        let before = call.survey.answerCount
        call.survey.answerNext([miss.silence(for: call)])
        if !atTheEnd {
            await call.input.refreshFilter()
            #expect(call.survey.answerCount == before + 2)
            #expect(call.input.meeting.approvedApp == call.app)
        }
        call.hangUp()
        #expect(await call.report() == true)
        #expect(call.survey.answerCount == before + (atTheEnd ? 2 : 3))
        #expect(stops(call).isEmpty)
        #expect(windowLooks(call) == 1)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test(arguments: Miss.allCases)
    func aWindowThatStaysUnreadableEndsTheCall(_ miss: Miss) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        let before = call.survey.answerCount
        call.survey.set(miss.silence(for: call))
        await call.input.refreshFilter()
        #expect(call.survey.answerCount == before + 2)
        #expect(windowLooks(call) == 1)
        #expect(stops(call) == [miss.stop])
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
    }

    @Test(arguments: Miss.allCases)
    func aPrivateWindowOpenedBeforeTheSecondLookEndsTheCall(_ miss: Miss) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        call.survey.answerNext([miss.silence(for: call), call.privateBrowser])
        await call.input.refreshFilter()
        #expect(windowLooks(call) == 1)
        #expect(stops(call) == ["call sound stopped: a privacy check muted the call app"])
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
    }

    enum Certain: CaseIterable, Sendable {
        case privateWindow, privateBesideEverySound, everySound, excludedBesideUnreadable
    }

    @Test(arguments: Certain.allCases)
    func aSureFindingGetsNoSecondLook(_ kind: Certain) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        var silence = call.privateBrowser
        switch kind {
        case .privateWindow: break
        case .privateBesideEverySound:
            silence.everything = true
            silence.everySoundUnreadOnly = true
        case .everySound: silence = AudioSilence(bundleIDs: [], everything: true)
        case .excludedBesideUnreadable:
            silence = Miss.callBrowser.silence(for: call)
            silence.bundleIDs = [call.app.bundleID]
        }
        let before = call.survey.answerCount
        call.survey.answerNext([silence])
        await call.input.refreshFilter()
        #expect(call.survey.answerCount == before + 1)
        #expect(windowLooks(call) == 0)
        #expect(call.input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test(arguments: Miss.allCases)
    func soundUntilTheSecondLookEndsIsThrownAway(_ miss: Miss) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        let (survey, source, clock) = (call.survey, call.source, call.clock)
        source.push(TestAudio.syllables(seconds: 0.5), startingAt: call.at(14.2))
        let before = survey.answerCount
        let released = call.input.ledger.snapshot.released
        #expect(call.input.lock.withLock { call.input.held.heldSeconds } > 0.4)
        let (later, finished) = (call.at(15.05), call.at(15.4))
        survey.answerNext([miss.silence(for: call)])
        survey.onEachAnswer { count in
            guard count == before + 2 else { return }
            source.push(TestAudio.syllables(seconds: 0.3), startingAt: later)
            clock.set(finished)
        }
        await call.input.refreshFilter()
        #expect(call.input.meeting.approvedApp == call.app)
        #expect(call.input.lock.withLock { call.input.held.heldSeconds } == 0)
        #expect(call.input.ledger.snapshot.released == released)

        source.push(TestAudio.syllables(seconds: 0.1), startingAt: call.at(15.3))
        #expect(call.input.lock.withLock { call.input.held.heldSeconds } == 0)
        source.push(TestAudio.syllables(seconds: 0.2), startingAt: call.at(15.5))
        clock.set(call.at(15.8))
        await call.input.refreshFilter()
        #expect(abs(call.input.ledger.snapshot.released - released - 0.2) < 0.001)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(stops(call).isEmpty)
        await call.close()
    }

    @Test(arguments: Miss.allCases)
    func lateSoundFromBeforeTheSecondLookIsThrownAway(_ miss: Miss) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        let recorded = SuspendingClock.now
        call.survey.answerNext([miss.silence(for: call)])
        await call.input.refreshFilter()
        call.source.push(
            TestAudio.syllables(seconds: 0.1),
            startingAt: call.at(15),
            captured: .at(recorded)
        )
        #expect(call.input.lock.withLock { call.input.held.heldSeconds } == 0)
        call.source.push(
            TestAudio.syllables(seconds: 0.1),
            startingAt: call.at(15.1),
            captured: .at(.now)
        )
        #expect(call.input.lock.withLock { call.input.held.heldSeconds } > 0.09)
        #expect(stops(call).isEmpty)
        await call.close()
    }

    @Test(arguments: Miss.allCases, [false, true])
    func hangingUpAroundAMissKeepsOnlyTheSoundBeforeIt(
        _ miss: Miss,
        duringTheSecondLook: Bool
    ) async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.answerNext([miss.silence(for: call)])
        var checking: Task<Void, Never>?
        if duringTheSecondLook {
            call.survey.hang()
            checking = Task { await call.input.refreshFilter() }
            try #require(await eventually(within: 60) { call.survey.isWaiting })
            call.survey.finishOneAndHoldTheNext()
            try #require(await eventually(within: 60) { call.survey.isWaiting })
        }
        call.hangUp()
        if duringTheSecondLook {
            #expect(await eventually(within: 60) { !call.source.isRunning })
        }
        call.survey.stopHanging()
        await checking?.value
        #expect(await call.report() == false)
        #expect(windowLooks(call) == 1)
        #expect(stops(call).isEmpty)
        let saved = try call.saved()
        #expect(saved.count == 1)
        #expect(try #require(saved.first).endedAt <= call.at(13.1))
        await call.close()
    }

    @Test(arguments: Interruption.allCases)
    func anInterruptionBeforeTheSecondWindowLookStopsTheCall(_ kind: Interruption) async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 14)
        let (survey, input, source, epoch) = (call.survey, call.input, call.source, call.epoch)
        let before = survey.answerCount
        survey.answerNext([Miss.callBrowser.silence(for: call)])
        survey.onEachAnswer { count in
            guard count == before + 2 else { return }
            switch kind {
            case .pause: input.meeting.setSuspended(true, discarding: true)
            case .lock: epoch.withLock { $0 = nil }
            case .permission: source.setPermission(.missing("Screen Recording"))
            }
        }
        await input.refreshFilter()
        #expect(survey.answerCount == before + 2)
        #expect(input.meeting.approvedApp == nil)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func aCallThatEndsNormallyLogsNoStop() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.hangUp()
        #expect(await call.report() == true)
        #expect(stops(call).isEmpty)
        await call.close()
    }
}

struct UnclearCallTests {
    @Test func wordsFromAnUnclearMomentAreKeptOnceTheCallIsConfirmedAgain() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(10))
        for second in 11...13 {
            #expect(call.isUnclear(at: second))
            await call.input.refreshFilter()
        }
        #expect(!(await call.recorder.isHoldingAudio()))
        for second in 14...15 {
            call.confirm(at: second)
            await call.input.refreshFilter()
        }
        call.hangUp()
        #expect(await call.report() == true)
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt >= call.at(13.7))
        await call.close()
    }

    @Test(arguments: [false, true])
    func soundFromAnUnclearMomentIsThrownAwayIfTheCallIsNotConfirmedAgain(
        checkedMeanwhile: Bool
    ) async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 {
            call.confirm(at: second)
            if second == 6 {
                call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(6))
            }
        }
        call.source.push(Array(repeating: 0.5, count: 3 * 16_000), startingAt: call.at(10.2))
        for second in 11...14 {
            #expect(call.isUnclear(at: second))
            if checkedMeanwhile { await call.input.refreshFilter() }
        }
        call.hangUp()
        _ = await call.report()
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.startedAt <= call.at(6))
        #expect(clip.endedAt >= call.at(9.7))
        #expect(clip.endedAt <= call.at(10))
        #expect(await eventually(within: 60) { !call.handler.chunks.isEmpty })
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
        await call.close()
    }

    @Test func theCutFindsTheLastConfirmationAlsoAfterALongUnclearMoment() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 7.7), startingAt: call.at(8))
        #expect(call.isUnclear(at: 12))
        #expect(call.isUnclear(at: 14))
        call.clock.set(call.at(16.3))
        call.hangUp()
        _ = await call.report()
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(8))
        #expect(clip.endedAt > call.at(9.5))
        #expect(clip.endedAt <= call.at(10))
        await call.close()
    }

    @Test func aWholeSentenceFromAnUnclearMomentIsNotSavedEarly() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(
            TestAudio.syllables(seconds: 0.6) + TestAudio.silence(seconds: 3.2),
            startingAt: call.at(10.1)
        )
        for second in 11...14 {
            #expect(call.isUnclear(at: second))
            await call.input.refreshFilter()
        }
        #expect(await eventually(within: 1) { (try? call.saved().isEmpty) == false } == false)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test func aConfirmedSentenceIsSavedWhileEveryPrivacyCheckMeetsAnUnclearMoment() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(
            TestAudio.syllables(seconds: 3.7) + TestAudio.silence(seconds: 4.2),
            startingAt: call.at(10)
        )
        for second in 11...19 {
            if second.isMultiple(of: 2) {
                call.confirm(at: second)
            } else {
                #expect(call.isUnclear(at: second))
                await call.input.refreshFilter()
            }
        }
        #expect(call.input.heldSeconds == 0)
        #expect(await eventually(within: 60) { (try? call.saved().isEmpty) == false })
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt >= call.at(13.7))
        #expect(clip.endedAt <= call.at(18))
        await call.close()
    }

    @Test func anUnclearCheckHandsOverSoundOnlyUpToTheLastConfirmation() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(10))
        #expect(call.isUnclear(at: 11))
        await call.input.refreshFilter()
        call.confirm(at: 12)
        call.source.push(Array(repeating: 0.5, count: 4800), startingAt: call.at(12.2))
        #expect(call.isUnclear(at: 13))
        let released = call.input.ledger.snapshot.released
        await call.input.refreshFilter()
        #expect(abs(call.input.heldSeconds - 0.3) < 0.001)
        #expect(call.input.ledger.snapshot.released - released > 1.8)
        #expect(call.isUnclear(at: 14))
        await call.input.refreshFilter()
        #expect(abs(call.input.heldSeconds - 0.3) < 0.001)
        call.hangUp()
        _ = await call.report()
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt > call.at(11.5))
        #expect(clip.endedAt <= call.at(12))
        #expect(await eventually(within: 60) { !call.handler.chunks.isEmpty })
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
        await call.close()
    }

    @Test(arguments: [false, true])
    func anUnreadableWindowInAnUnclearMomentCostsOnlyWhatNoCheckHadCleared(
        whileLooking: Bool
    ) async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(8))
        #expect(call.isUnclear(at: 12))
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds > 1.5)
        call.confirm(at: 13)
        call.source.push(Array(repeating: 0.5, count: 8000), startingAt: call.at(13.2))
        #expect(call.isUnclear(at: 14))
        var silence = AudioSilence(bundleIDs: [], everything: true)
        silence.everySoundUnreadOnly = true
        silence.unreadOnly = ["com.example.browser"]
        call.survey.answerNext([silence])
        var checking: Task<Void, Never>?
        if whileLooking {
            call.survey.hang()
            checking = Task { await call.input.refreshFilter() }
            try #require(await eventually(within: 60) { call.survey.isWaiting })
            call.survey.finishOneAndHoldTheNext()
            try #require(await eventually(within: 60) { call.survey.isWaiting })
        }
        call.hangUp()
        if whileLooking {
            #expect(await eventually(within: 60) { !call.source.isRunning })
        }
        call.survey.stopHanging()
        await checking?.value
        #expect(await call.report() == false)
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(8))
        #expect(clip.endedAt > call.at(11.5))
        #expect(clip.endedAt <= call.at(13))
        #expect(await eventually(within: 60) { !call.handler.chunks.isEmpty })
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
        await call.close()
    }

    @Test(arguments: [false, true])
    func soundFromAfterALockInAnUnclearMomentIsNeverSaved(unlockedMeanwhile: Bool) async throws {
        let locked = OSAllocatedUnfairLock<Range<ContinuousClock.Instant>?>(initialState: nil)
        let call = try EndingCall(
            refuses: { heard in locked.withLock { $0?.contains(heard) ?? false } }
        )
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(10))
        #expect(call.isUnclear(at: 11))
        await call.input.refreshFilter()
        let unlock = call.clock.heard(at: call.at(unlockedMeanwhile ? 13 : 60))
        let lock = call.clock.heard(at: call.at(12))
        locked.withLock { $0 = lock..<unlock }
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(12))
        #expect(call.isUnclear(at: 13))
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds > 2.5)
        #expect(try call.saved().isEmpty)
        call.confirm(at: 14)
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds == 0)
        #expect(await eventually(within: 60) { (try? call.saved().isEmpty) == false })
        call.hangUp()
        #expect(await call.report() == false)
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt > call.at(11.5))
        #expect(clip.endedAt <= call.at(12))
        await call.close()
        #expect(!call.handler.chunks.isEmpty)
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
    }

    @Test(arguments: [30, 45, 60, 62])
    func aLockInAnUnclearMomentCostsAtMostTheOpenClip(lastConfirmed: Int) async throws {
        let call = try EndingCall()
        try await call.begin()
        call.confirm(at: 1)
        for second in 2...lastConfirmed {
            call.confirm(at: second)
            call.source.push(
                TestAudio.syllables(seconds: 1),
                startingAt: call.at(Double(second - 1))
            )
            await call.input.refreshFilter()
        }
        let closed = (lastConfirmed - 1) / 30
        #expect(await eventually(within: 60) { (try? call.saved().count) == closed })
        let before = try call.saved()
        let files = try call.files()
        #expect(call.isUnclear(at: lastConfirmed + 1))
        call.source.push(
            Array(repeating: 0.5, count: 16_000),
            startingAt: call.at(Double(lastConfirmed))
        )
        await call.input.refreshFilter()
        call.epoch.withLock { $0 = nil }
        call.hangUp()
        #expect(await call.report() == false)
        let saved = try call.saved()
        #expect(saved == before)
        #expect(try call.files() == files)
        var end = call.at(1)
        for clip in saved {
            #expect(abs(clip.startedAt.timeIntervalSince(end)) < 0.2)
            #expect(clip.endedAt.timeIntervalSince(clip.startedAt) > 29)
            end = clip.endedAt
        }
        #expect(call.at(Double(lastConfirmed)).timeIntervalSince(end) < 30.2)
        await call.close()
        #expect(call.handler.chunks.count == closed)
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
    }

    @Test(arguments: [false, true])
    func aDeleteFromOutsideTakesTheSoundThatWaits(isDeleted: Bool) async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(10))
        #expect(call.isUnclear(at: 11))
        await call.input.refreshFilter()
        #expect(call.isUnclear(at: 12))
        if isDeleted {
            let request = call.at(12)
            call.control.withLock { $0.discardBuffersRequestedAt = request }
        }
        #expect(call.isUnclear(at: 13))
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds > 1.5)
        #expect(try call.saved().isEmpty)
        call.confirm(at: 14)
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds == 0)
        call.hangUp()
        #expect(await call.report() == !isDeleted)
        #expect(try call.saved().count == (isDeleted ? 0 : 1))
        #expect(try call.files() == (isDeleted ? 0 : 1))
        await call.close()
        #expect(call.handler.chunks.isEmpty == isDeleted)
    }

    @Test(arguments: [false, true])
    func aLockDuringABrowserCallSavesNothingHeardAfterItWhileRecallHangs(
        isUnclear: Bool
    ) async throws {
        let locked = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let call = try EndingCall(
            isBrowser: true,
            refuses: { heard in locked.withLock { $0.map { heard >= $0 } ?? false } }
        )
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 4.5), startingAt: call.at(10))
        for second in 11...14 {
            if isUnclear {
                #expect(call.isUnclear(at: second))
            } else {
                call.confirm(at: second)
            }
        }
        let lock = call.clock.heard(at: call.at(14.5))
        locked.withLock { $0 = lock }
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(14.5))
        call.clock.set(call.at(15.9))
        await call.input.refreshFilter()
        if isUnclear {
            #expect(call.input.heldSeconds > 4)
        } else {
            #expect(await eventually(within: 60) { (try? call.saved().isEmpty) == false })
        }
        call.clock.set(call.at(17))
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(17))
        call.clock.set(call.at(19))
        await call.input.refreshFilter()
        #expect(call.input.meeting.approvedApp == nil)
        #expect(!call.isUnclear(at: 20))
        call.epoch.withLock { $0 = nil }
        call.recorder.endMeetingAudio()
        #expect(call.input.heldSeconds == 0)
        let saved = try call.saved()
        #expect(saved.count == (isUnclear ? 0 : 1))
        for clip in saved {
            #expect(clip.startedAt <= call.at(10))
            #expect(clip.endedAt > call.at(14))
            #expect(clip.endedAt <= call.at(14.5))
        }
        await call.close()
        #expect(try call.saved() == saved)
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
    }

    @Test func aLockRightAfterTheCallIsConfirmedAgainKeepsWhatWasSaidBefore() async throws {
        let locked = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let call = try EndingCall(
            refuses: { heard in locked.withLock { $0.map { heard >= $0 } ?? false } }
        )
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 4.5), startingAt: call.at(10))
        for second in 11...13 {
            #expect(call.isUnclear(at: second))
            await call.input.refreshFilter()
        }
        #expect(try call.saved().isEmpty)
        call.confirm(at: 14)
        let lock = call.clock.heard(at: call.at(14.5))
        locked.withLock { $0 = lock }
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(14.5))
        call.clock.set(call.at(15.9))
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds == 0)
        #expect(await eventually(within: 60) { (try? call.saved().isEmpty) == false })
        call.hangUp()
        #expect(await call.report() == false)
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt > call.at(14))
        #expect(clip.endedAt <= call.at(14.5))
        await call.close()
        #expect(!call.handler.chunks.isEmpty)
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
    }

    private func checkThatMeetsTheHangUp(_ call: EndingCall) async -> Bool {
        await call.recorder.apply(RecordingState())
        let ended = OSAllocatedUnfairLock(initialState: false)
        call.survey.onEachAnswer { [input = call.input] _ in
            let ending = input.finishMeeting() != nil
            ended.withLock { $0 = $0 || ending }
        }
        await call.input.refreshFilter()
        return ended.withLock { $0 }
    }

    @Test func aCheckThatNoticesTheHangUpFirstKeepsWhatWasCleared() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(8))
        #expect(call.isUnclear(at: 12))
        await call.input.refreshFilter()
        call.confirm(at: 13)
        call.source.push(Array(repeating: 0.5, count: 8000), startingAt: call.at(13.2))
        #expect(call.isUnclear(at: 14))
        #expect(await checkThatMeetsTheHangUp(call))
        await call.recorder.apply(RecordingState())
        #expect(!call.source.isRunning)
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(8))
        #expect(clip.endedAt > call.at(11.5))
        #expect(clip.endedAt <= call.at(13))
        #expect(await eventually(within: 60) { !call.handler.chunks.isEmpty })
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
        await call.close()
    }

    @Test func aPrivateWindowSeenJustAsTheCallEndsStillCostsTheUnclearedSound() async throws {
        let call = try EndingCall()
        try await call.begin()
        for second in 1...8 {
            call.confirm(at: second)
            if second == 6 {
                call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(6))
            }
        }
        await call.input.refreshFilter()
        call.source.push(TestAudio.syllables(seconds: 1.7), startingAt: call.at(8.2))
        for second in 9...10 { call.confirm(at: second) }
        call.survey.answerNext([call.privateBrowser])
        #expect(await checkThatMeetsTheHangUp(call))
        await call.recorder.apply(RecordingState())
        #expect(!call.source.isRunning)
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(6))
        #expect(clip.endedAt <= call.at(8.2))
        await call.close()
    }

    @Test(arguments: [false, true])
    func aCheckStillRunningWhenTheCallEndsCounts(inABrowser: Bool) async throws {
        let call = try EndingCall(isBrowser: inABrowser)
        try await call.begin()
        for second in 1...8 {
            call.confirm(at: second)
            if second == 6 {
                call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(6))
            }
        }
        await call.input.refreshFilter()
        call.source.push(TestAudio.syllables(seconds: 1.7), startingAt: call.at(8.2))
        call.clock.set(call.at(8.1))
        for second in 9...10 { call.confirm(at: second) }
        await call.recorder.apply(RecordingState())
        call.survey.answerNext([
            inABrowser
                ? AudioSilence(bundleIDs: [], everything: true, isBlockedSite: true)
                : call.privateBrowser
        ])
        call.survey.hang()
        let check = Task { await call.input.refreshFilter() }
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.hangUp()
        try #require(await eventually(within: 60) { !call.source.isRunning })
        call.survey.stopHanging()
        await check.value
        _ = await call.report()
        let clip = try #require(try call.saved().first)
        #expect(clip.startedAt <= call.at(6))
        #expect(clip.endedAt <= call.at(8.2))
        await call.close()
    }

    @Test func anOldCheckThatAnswersLateLeavesTheNewerAnswer() throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        func answer(for session: Int, _ silence: AudioSilence) {
            call.input.noteRefusal(
                of: call.app,
                among: [call.app, call.next],
                silence: silence,
                session: session
            )
        }
        answer(for: 1, AudioSilence(bundleIDs: []))
        #expect(call.input.refusedSession == nil)
        answer(for: 1, call.privateBrowser)
        #expect(call.input.refusedSession == 1)
        answer(for: 3, call.privateBrowser)
        answer(for: 2, call.privateBrowser)
        #expect(call.input.refusedSession == 3)
    }

    @Test func soundWaitsByItselfForSevenAndAHalfSecondsAtMost() async throws {
        let call = try EndingCall(waitsByItself: true)
        let meeting = call.input.meeting
        meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        let generation = meeting.generation
        for (second, isApproved, isUnclear) in [
            (2.4, true, false), (2.6, true, true), (7.4, true, true), (7.5, false, true),
        ] {
            call.clock.set(call.at(second))
            #expect((meeting.approvedApp == call.app) == isApproved)
            #expect(meeting.allows(generation) == isApproved)
            #expect((meeting.unclearSince != nil) == isUnclear)
        }
        call.confirm(at: 10)
        #expect(meeting.approvedApp == nil)
        call.confirm(at: 20, continuing: false)
        call.clock.set(call.at(23))
        #expect(meeting.approvedApp == call.app)
        meeting.refuseWait()
        #expect(meeting.approvedApp == nil && meeting.finish() == nil)
        await call.close()
    }

    @Test(arguments: [false, true])
    func soundFromALateLookIsSavedOnlyOnceTheCallIsConfirmed(isConfirmed: Bool) async throws {
        let call = try EndingCall(waitsByItself: true)
        try await call.begin()
        for second in 1...10 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(8))
        await call.input.refreshFilter()
        call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(11))
        call.clock.set(call.at(14))
        await call.input.refreshFilter()
        #expect(abs(call.input.heldSeconds - 1.9) < 0.001)
        #expect(try call.saved().isEmpty)
        if isConfirmed {
            call.confirm(at: 15)
            await call.input.refreshFilter()
            #expect(call.input.heldSeconds < 0.001)
        } else {
            call.clock.set(call.at(16))
        }
        call.hangUp()
        _ = await call.report()
        let clips = try call.saved().sorted { $0.startedAt < $1.startedAt }
        let end = try #require(clips.map(\.endedAt).max())
        #expect(try #require(clips.first).startedAt <= call.at(8))
        #expect((end > call.at(12.5)) == isConfirmed)
        #expect(end <= call.at(isConfirmed ? 13 : 10))
        await call.close()
    }

    @Test func anUnclearMomentLastsLessThanFiveSeconds() async throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        #expect(!call.isUnclear(at: 0))
        call.confirm(at: 0, continuing: false)
        for second in 1...4 { #expect(call.isUnclear(at: second)) }
        #expect(!call.isUnclear(at: 5))
        call.confirm(at: 6)
        #expect(call.input.meeting.approvedApp == call.app)
        #expect(call.input.meeting.unclearSince == nil)
        for second in 7...10 { #expect(call.isUnclear(at: second)) }
        #expect(!call.isUnclear(at: 11))
        call.clock.set(call.at(12.6))
        #expect(call.input.meeting.approvedApp == nil)
        #expect(!call.isUnclear(at: 13))
        await call.close()
    }

    @Test func onlyTheAcceptedCallMayBeUnclear() async throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        #expect(
            !call.recorder.waitUnclearMeeting(
                bundleID: call.next.bundleID,
                pid: call.next.processID
            )
        )
        #expect(
            !call.recorder.waitUnclearMeeting(
                bundleID: call.app.bundleID,
                pid: call.next.processID
            )
        )
        #expect(call.input.meeting.unclearSince == nil)
        call.input.meeting.setSuspended(true, discarding: true)
        #expect(!call.isUnclear(at: 1))
        call.input.meeting.setSuspended(false, discarding: true)
        #expect(!call.isUnclear(at: 1))
        await call.close()
    }
}

struct MeetingEndTests {
    @Test(arguments: [13.0, 14.0, 14.9])
    func theLastSentenceBeforeTheCallEndsIsSaved(lastSurvey: Double) async throws {
        let call = try EndingCall()
        try await call.talk(
            lastSurvey: lastSurvey,
            closing: Array(repeating: 0.5, count: 8000)
        )
        call.hangUp()
        #expect(await call.report() == true)
        #expect(!call.source.isRunning)
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.startedAt <= call.at(10))
        #expect(clip.endedAt >= call.at(13.7))
        #expect(clip.endedAt <= call.at(14))
        #expect(await eventually(within: 60) { !call.handler.chunks.isEmpty })
        let samples = call.handler.chunks.flatMap(\.samples)
        #expect(!samples.contains(0.5))
        #expect(samples.count >= Int(3.7 * TestAudio.rate))
        await call.close()
    }

    @Test func theLastSentenceReachesTheTranscriptAfterReopening() async throws {
        let base = try makeTestContext()
        let url = base.dataDirectory.appendingPathComponent("call.db")
        let keys = InMemoryKeyStore()
        let database = try RecallDatabase(databaseURL: url, keyStore: keys)
        let context = CaptureContext(
            config: base.config,
            hardware: base.hardware,
            database: database,
            mediaFiles: base.mediaFiles
        )
        let line = "I will move the calendar invite to Wednesday at noon."
        let pipeline = TranscriptionPipeline(
            engine: ScriptedEngine { samples in
                let end = Double(samples.count) / TestAudio.rate
                return [TranscriptSegment(start: 1, end: min(4.7, end), text: line)]
            },
            makeDiarizer: { _ in nil },
            database: database,
            storedAudio: FakeStoredAudio()
        )
        let call = try EndingCall(handler: pipeline, context: context)
        try await call.talk()
        call.hangUp()
        #expect(await call.report() == true)
        await call.recorder.stop()
        await call.recorder.waitForChunkHandler()
        await pipeline.waitUntilIdle()
        let reopened = try RecallDatabase(databaseURL: url, keyStore: keys)
        let rows = try reopened.transcripts.segments(
            startedFrom: call.at(0),
            to: call.at(14),
            speaker: nil,
            limit: 10,
            withTextOnly: true,
            micOnly: false
        )
        #expect(rows.map(\.text) == [line])
        #expect(rows.allSatisfy { $0.endedAt <= call.at(14) })
        await call.close()
    }

    enum PrivacyStop: CaseIterable, Sendable {
        case pause, savedPause, lock, lockThenUnlock, stopNotes, callMode, sleep, quit
        case permission, excluded, privateWindow, browserPrivateWindow, appGone, delete
    }

    private func apply(_ stop: PrivacyStop, to call: EndingCall) async {
        switch stop {
        case .pause: await call.recorder.apply(RecordingState(paused: true))
        case .savedPause: call.control.withLock { $0.paused = true }
        case .lock: call.epoch.withLock { $0 = nil }
        case .lockThenUnlock: call.epoch.withLock { $0 = 1 }
        case .stopNotes: call.recorder.endMeetingAudio()
        case .callMode: await call.recorder.apply(RecordingState(callMode: true))
        case .sleep: await call.recorder.setAsleep(true, start: 1)
        case .quit: await call.recorder.stop()
        case .permission: call.source.setPermission(.missing("Screen Recording"))
        case .excluded: call.survey.set(AudioSilence(bundleIDs: [call.app.bundleID]))
        case .privateWindow: call.survey.set(AudioSilence(bundleIDs: [], everything: true))
        case .browserPrivateWindow: call.survey.set(call.privateBrowser)
        case .appGone: call.source.setApps([call.next])
        case .delete: await call.recorder.discardBuffered()
        }
    }

    @Test(arguments: PrivacyStop.allCases)
    func aPrivacyStopJustBeforeTheEndDiscardsTheClip(_ stop: PrivacyStop) async throws {
        let call = try EndingCall()
        try await call.talk()
        if [.privateWindow, .browserPrivateWindow, .excluded].contains(stop) {
            call.windows.fire()
        }
        await apply(stop, to: call)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test(arguments: PrivacyStop.allCases, [false, true])
    func aPrivacyStopDuringAnUnclearMomentDiscardsTheClip(
        _ stop: PrivacyStop,
        whileRecallLooksLate: Bool
    ) async throws {
        let call = try EndingCall(waitsByItself: whileRecallLooksLate)
        try await call.talk()
        if whileRecallLooksLate {
            call.source.push(TestAudio.syllables(seconds: 1.9), startingAt: call.at(14.5))
            call.clock.set(call.at(17))
            #expect(call.input.meeting.unclearSince != nil)
        } else {
            #expect(call.isUnclear(at: 15))
        }
        await call.input.refreshFilter()
        if [.privateWindow, .browserPrivateWindow, .excluded].contains(stop) {
            call.windows.fire()
        }
        await apply(stop, to: call)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test func aPrivateBrowserWindowOpenFromTheStartIsNeverHeard() async throws {
        let call = try EndingCall()
        call.survey.set(call.privateBrowser)
        call.input.meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        try await call.recorder.start()
        try #require(await eventually(within: 60) { call.input.meeting.approvedApp == nil })
        #expect(call.source.filters.isEmpty)
        for second in 1...14 {
            call.confirm(at: second)
            if second == 10 {
                call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(10))
            }
            await call.input.refreshFilter()
        }
        call.hangUp()
        #expect(await call.report() == false)
        #expect(call.source.filters.isEmpty)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test(arguments: PrivacyStop.allCases)
    func aPrivacyStopDuringTheFinalCheckDiscardsTheClip(_ stop: PrivacyStop) async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        #expect(!call.source.isRunning)
        let stopping = Task { await apply(stop, to: call) }
        if [.pause, .callMode, .sleep, .quit, .stopNotes].contains(stop) {
            #expect(await eventually(within: 60) { !call.input.meeting.isEnding })
        } else {
            await stopping.value
        }
        call.survey.stopHanging()
        await stopping.value
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test(arguments: [PrivacyStop.savedPause, .lock, .lockThenUnlock, .permission, .stopNotes])
    func aPrivacyStopDuringTheSaveRemovesTheClip(_ stop: PrivacyStop) async throws {
        let base = try makeTestContext()
        let onSave = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let call = try EndingCall(context: saving(in: base, onSave: onSave))
        onSave.withLock {
            $0 = { [control = call.control, epoch = call.epoch, call] in
                switch stop {
                case .savedPause: control.withLock { $0.paused = true }
                case .lock: epoch.withLock { $0 = nil }
                case .lockThenUnlock: epoch.withLock { $0 = 1 }
                case .permission: call.source.setPermission(.missing("Screen Recording"))
                default: call.recorder.endMeetingAudio()
                }
            }
        }
        try await call.talk()
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    private func saving(
        in base: CaptureContext,
        onSave: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    ) -> CaptureContext {
        CaptureContext(
            config: base.config,
            hardware: base.hardware,
            database: base.database,
            mediaFiles: LazyMediaFiles {
                onSave.withLock { $0 }?()
                return try base.mediaFiles.store()
            }
        )
    }

    @Test func aCallEndingWhileAnEarlierClipIsSavingKeepsThatClipWhole() async throws {
        let base = try makeTestContext()
        let onSave = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let call = try EndingCall(context: saving(in: base, onSave: onSave))
        onSave.withLock { $0 = { [call] in call.hangUp() } }
        try await call.talk(2, from: 9, quiet: 3.8, lastSurvey: 14.9)
        #expect(await call.report() == true)
        let saved = try call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.endedAt > call.at(13.7))
        #expect(clip.endedAt <= call.at(14))
        await call.close()
        #expect(call.handler.chunks.count == 1)
    }

    @Test func withdrawingConsentDuringTheFinalCheckDiscardsOnlyThatCall() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        let reports = call.reports
        let withdraw = call.recorder.finishMeetingAudio { complete in
            reports.withLock { $0.append(complete) }
        }
        call.recorder.updateMeetingAudio(bundleID: call.next.bundleID, pid: call.next.processID)
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        withdraw()
        call.survey.stopHanging()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        #expect(await eventually(within: 60) { call.source.isRunning })
        #expect(call.input.meeting.approvedApp == call.next)
        await call.close()
    }

    @Test func aClipRemovedBeforeTheReportIsNotCalledComplete() async throws {
        let call = try EndingCall()
        try await call.talk()
        let segments = call.context.database.audioSegments
        call.onControl.withLock {
            $0 = {
                let rows = try? segments.segments(from: .distantPast, to: .distantFuture)
                for row in rows ?? [] {
                    if let id = row.id { _ = try? segments.delete(id: id) }
                }
            }
        }
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func aPauseBeforeTranscriptionMarksTheReviewIncompleteAgain() async throws {
        let engine = GatedEngine()
        let context = try makeTestContext()
        let pipeline = TranscriptionPipeline(
            engine: engine,
            makeDiarizer: { _ in nil },
            database: context.database,
            storedAudio: FakeStoredAudio()
        )
        let call = try EndingCall(handler: pipeline, context: context)
        let earlier = try insertAudioSegment(context.database, startedAt: call.at(-60))
        var blocker = AudioChunk(stream: .system, startedAt: call.at(-60), samples: loudSecond)
        blocker.audioSegment = earlier
        let blocking = blocker
        Task { try? await pipeline.handle(blocking) }
        #expect(await eventually(within: 60) { await engine.waitingCount == 1 })
        try await call.talk()
        call.hangUp()
        #expect(await call.report() == true)
        #expect(try call.saved().count == 2)
        let lost = OSAllocatedUnfairLock<[ClosedRange<Date>]>(initialState: [])
        call.recorder.onLostSound { range in lost.withLock { $0.append(range) } }
        await call.recorder.apply(RecordingState(paused: true))
        #expect(lost.withLock { $0.count } == 1)
        #expect(lost.withLock { $0.allSatisfy { $0.overlaps(call.at(10)...call.at(14)) } })
        #expect(await call.report(2) == false)
        #expect(try call.saved().map(\.id) == [earlier.id])
        await engine.openGate()
        await call.close()
    }

    enum CallClip: CaseIterable, Sendable { case savedDuringTheCall, savedAtTheEnd, beingSaved }

    @Test(.timeLimit(.minutes(20)), arguments: CallClip.allCases)
    func aPauseAfterACallDeletesItsSoundWhileTheDatabaseIsHeld(_ clip: CallClip) async throws {
        let engine = GatedEngine()
        let context = try makeTestContext()
        let pipeline = TranscriptionPipeline(
            engine: engine,
            makeDiarizer: { _ in nil },
            database: context.database,
            storedAudio: FakeStoredAudio()
        )
        let call = try EndingCall(handler: pipeline, context: context)
        let earlier = try insertAudioSegment(context.database, startedAt: call.at(-300))
        var blocker = AudioChunk(stream: .system, startedAt: call.at(-300), samples: loudSecond)
        blocker.audioSegment = earlier
        let blocking = blocker
        Task { try? await pipeline.handle(blocking) }
        #expect(await eventually(within: 300) { await engine.waitingCount == 1 })
        let lost = OSAllocatedUnfairLock<[ClosedRange<Date>]>(initialState: [])
        call.recorder.onLostSound { range in lost.withLock { $0.append(range) } }
        if clip == .savedDuringTheCall {
            try await call.talk(2, from: 9, quiet: 3.8, lastSurvey: 14.9)
            #expect(await eventually(within: 300) { (try? call.saved().count) == 2 })
        } else {
            try await call.talk()
        }
        let held = OSAllocatedUnfairLock<HeldDatabase?>(initialState: nil)
        if clip == .savedAtTheEnd {
            call.onControl.withLock {
                $0 = {
                    if let database = held.withLock({ $0 }) {
                        database.waitUntilHeld(atMost: 5)
                        return
                    }
                    let rows = try? context.database.audioSegments.segments(
                        from: .distantPast,
                        to: .distantFuture
                    )
                    guard rows?.count == 2 else { return }
                    held.withLock { $0 = $0 ?? HeldDatabase(context.database) }
                }
            }
            call.hangUp()
            #expect(await eventually(within: 300) { held.withLock { $0 } != nil })
        } else {
            held.withLock { $0 = HeldDatabase(context.database) }
        }
        let database = try #require(held.withLock { $0 })
        try #require(await database.isHeld())
        if clip != .savedAtTheEnd { call.hangUp() }
        #expect(await eventually(within: 300) { !call.source.isRunning })
        #expect(await eventually(within: 300) { (try? call.files()) == 1 })
        switch clip {
        case .savedDuringTheCall:
            #expect(await call.report() == true)
        case .savedAtTheEnd:
            try await Task.sleep(for: .milliseconds(200))
            #expect(call.reports.withLock { $0.isEmpty })
        case .beingSaved: break
        }
        let pausing = Task { await call.recorder.apply(RecordingState(paused: true)) }
        #expect(await eventually(within: 300) { (try? call.files()) == 0 })
        database.release()
        await pausing.value
        #expect(await call.report() == (clip == .savedDuringTheCall))
        #expect(call.reports.withLock { $0.count } == 1)
        #expect(lost.withLock { $0.count } == (clip == .beingSaved ? 0 : 1))
        #expect(try call.saved().map(\.id) == [earlier.id])
        #expect(try call.files() == 0)
        await engine.openGate()
        await call.close()
    }

    @Test func aStalledPrivacyCheckSavesNothingAndTheNextCallStillRecords() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.deadline.setFiresAtOnce(true)
        call.deadline.releaseAll()
        #expect(await call.report() == false)
        call.deadline.setFiresAtOnce(false)
        #expect(try call.saved().isEmpty)
        call.survey.stopHanging()
        let input = call.input
        try #require(
            await eventually(within: 60) {
                input.lock.withLock { !input.surveyCalls.anyOverdue }
            }
        )
        call.confirm(at: 20, continuing: false)
        try #require(await call.startsRecording())
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(20))
        call.confirm(at: 22)
        call.hangUp()
        #expect(await call.report(2) == true)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func aFailedWriteIsReportedAndLeavesNoFile() async throws {
        let base = try makeTestContext()
        let url = base.dataDirectory.appendingPathComponent("busy.db")
        let keys = InMemoryKeyStore()
        let database = try RecallDatabase(databaseURL: url, keyStore: keys)
        let writer = try RecallDatabase(databaseURL: url, keyStore: keys)
        database.database.setBusyTimeout(milliseconds: 0)
        let call = try EndingCall(
            context: CaptureContext(
                config: base.config,
                hardware: base.hardware,
                database: database,
                mediaFiles: base.mediaFiles
            )
        )
        try await call.talk()
        try writer.database.execute("BEGIN IMMEDIATE")
        call.hangUp()
        #expect(await call.report() == false)
        try writer.database.execute("COMMIT")
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        #expect(PendingMediaRows.count(in: try base.mediaFiles.store().folder) == 0)
        await call.close()
    }

    private func busyCall(
        app: String = "com.example.meeting",
        onRetry: OSAllocatedUnfairLock<(@Sendable (RecallDatabase) -> Void)?>
    ) throws -> (call: EndingCall, writer: RecallDatabase) {
        let base = try makeTestContext()
        let url = base.dataDirectory.appendingPathComponent("busy.db")
        let keys = InMemoryKeyStore()
        let database = try RecallDatabase(databaseURL: url, keyStore: keys)
        let writer = try RecallDatabase(databaseURL: url, keyStore: keys)
        database.database.setBusyTimeout(milliseconds: 0)
        let call = try EndingCall(
            app: app,
            context: CaptureContext(
                config: base.config,
                hardware: base.hardware,
                database: database,
                mediaFiles: base.mediaFiles
            ),
            busyRetry: BusyRetry(attempts: 2) { onRetry.withLock { $0 }?(writer) }
        )
        return (call, writer)
    }

    @Test(arguments: ["com.example.meeting", "us.zoom.xos", "com.google.Chrome"], [false, true])
    func aDeleteDuringABusySaveDropsThatClipAndTheCallGoesOn(app: String, databaseFreesUp: Bool)
        async throws
    {
        let onRetry = OSAllocatedUnfairLock<(@Sendable (RecallDatabase) -> Void)?>(
            initialState: nil
        )
        let (call, writer) = try busyCall(app: app, onRetry: onRetry)
        let request = call.at(14.9)
        let asked = OSAllocatedUnfairLock(initialState: false)
        onRetry.withLock {
            $0 = { [control = call.control] writer in
                control.withLock { $0.discardBuffersRequestedAt = request }
                if databaseFreesUp { try? writer.database.execute("COMMIT") }
                asked.withLock { $0 = true }
            }
        }
        try writer.database.execute("BEGIN IMMEDIATE")
        try await call.talk(2, from: 9, quiet: 3.8, lastSurvey: 14.9)
        try #require(await eventually(within: 60) { asked.withLock { $0 } })
        await call.recorder.discardBuffered()
        if !databaseFreesUp { try writer.database.execute("COMMIT") }
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        #expect(call.source.isRunning)

        call.confirm(at: 16)
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(16))
        call.confirm(at: 17)
        call.confirm(at: 18)
        call.hangUp()
        #expect(await call.report() == false)
        let saved = try call.saved()
        #expect(saved.count == 1)
        #expect(saved.allSatisfy { $0.startedAt >= request })
        await call.close()
        #expect(call.handler.chunks.count == 1)
    }

    @Test(arguments: ["com.example.meeting", "us.zoom.xos", "com.google.Chrome"], [false, true])
    func aDeleteWhileTheLastClipIsSavedDropsIt(app: String, databaseFreesUp: Bool) async throws {
        let onRetry = OSAllocatedUnfairLock<(@Sendable (RecallDatabase) -> Void)?>(
            initialState: nil
        )
        let (call, writer) = try busyCall(app: app, onRetry: onRetry)
        onRetry.withLock {
            $0 = { [control = call.control, request = call.at(15)] writer in
                control.withLock { $0.discardBuffersRequestedAt = request }
                if databaseFreesUp { try? writer.database.execute("COMMIT") }
            }
        }
        try await call.talk()
        try writer.database.execute("BEGIN IMMEDIATE")
        call.hangUp()
        #expect(await call.report() == false)
        if !databaseFreesUp { try writer.database.execute("COMMIT") }
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test func aDeleteDropsAClipHeldBackBeforeTheEndingStarts() async throws {
        let onRetry = OSAllocatedUnfairLock<(@Sendable (RecallDatabase) -> Void)?>(
            initialState: nil
        )
        let (call, writer) = try busyCall(onRetry: onRetry)
        let ended = OSAllocatedUnfairLock(initialState: false)
        onRetry.withLock {
            $0 = { [input = call.input, control = call.control, request = call.at(15)] writer in
                let ending = input.finishMeeting() != nil
                control.withLock { $0.discardBuffersRequestedAt = request }
                try? writer.database.execute("COMMIT")
                ended.withLock { $0 = ending }
            }
        }
        try writer.database.execute("BEGIN IMMEDIATE")
        try await call.talk(2, from: 9, quiet: 3.8, lastSurvey: 14.9)
        try #require(await eventually(within: 60) { ended.withLock { $0 } })
        await call.recorder.discardBuffered()
        await call.recorder.apply(RecordingState())
        #expect(!call.source.isRunning)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    enum SlowSave: CaseIterable, Sendable {
        case slow, busyOnce, diskFull
    }

    private func slowCall(
        _ kind: SlowSave,
        duringSave: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    ) throws -> (call: EndingCall, writer: RecallDatabase) {
        let base = try makeTestContext()
        let url = base.dataDirectory.appendingPathComponent("slow.db")
        let keys = InMemoryKeyStore()
        let database = try RecallDatabase(databaseURL: url, keyStore: keys)
        let writer = try RecallDatabase(databaseURL: url, keyStore: keys)
        database.database.setBusyTimeout(milliseconds: 0)
        let call = try EndingCall(
            context: CaptureContext(
                config: base.config,
                hardware: base.hardware,
                database: database,
                mediaFiles: LazyMediaFiles {
                    if kind != .busyOnce { duringSave.withLock { $0 }?() }
                    if kind == .diskFull { throw CocoaError(.fileWriteOutOfSpace) }
                    return try base.mediaFiles.store()
                }
            ),
            busyRetry: BusyRetry(attempts: 2) {
                if kind == .busyOnce { duringSave.withLock { $0 }?() }
                try? writer.database.execute("COMMIT")
            }
        )
        return (call, writer)
    }

    @Test(arguments: SlowSave.allCases)
    func theEndIsReportedOnlyAfterTheSaveSettles(_ kind: SlowSave) async throws {
        let duringSave = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let (call, writer) = try slowCall(kind, duringSave: duringSave)
        let reported = OSAllocatedUnfairLock<[Int]>(initialState: [])
        duringSave.withLock {
            $0 = { [reports = call.reports] in
                let before = reports.withLock { $0.count }
                Thread.sleep(forTimeInterval: 0.1)
                let after = reports.withLock { $0.count }
                reported.withLock { $0 += [before, after] }
            }
        }
        try await call.talk()
        if kind == .busyOnce { try writer.database.execute("BEGIN IMMEDIATE") }
        call.hangUp()
        #expect(await call.report() == (kind != .diskFull))
        #expect(reported.withLock { $0 } == [0, 0])
        #expect(try call.saved().count == (kind == .diskFull ? 0 : 1))
        await call.close()
    }

    @Test(arguments: SlowSave.allCases)
    func quittingDuringTheSaveWaitsForItButDropsTheClip(_ kind: SlowSave) async throws {
        let duringSave = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let (call, writer) = try slowCall(kind, duringSave: duringSave)
        let withdraw = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let quitting = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)
        let saveWentOn = OSAllocatedUnfairLock(initialState: false)
        duringSave.withLock {
            $0 = { [recorder = call.recorder] in
                withdraw.withLock { $0 }?()
                quitting.withLock {
                    $0 = Task {
                        await recorder.stop()
                        return saveWentOn.withLock { $0 }
                    }
                }
                Thread.sleep(forTimeInterval: 0.1)
                saveWentOn.withLock { $0 = true }
            }
        }
        try await call.talk()
        if kind == .busyOnce { try writer.database.execute("BEGIN IMMEDIATE") }
        withdraw.withLock { stored in
            stored = call.recorder.finishMeetingAudio { [reports = call.reports] complete in
                reports.withLock { $0.append(complete) }
            }
        }
        #expect(await call.report() == false)
        let quit = try #require(quitting.withLock { $0 })
        #expect(await quit.value)
        #expect(try call.saved().isEmpty)
        if kind != .diskFull { #expect(try call.files() == 0) }
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test(arguments: [false, true])
    func aClipLostDuringTheCallMakesTheReviewIncomplete(databaseFreesUp: Bool) async throws {
        let onRetry = OSAllocatedUnfairLock<(@Sendable (RecallDatabase) -> Void)?>(
            initialState: nil
        )
        let (call, writer) = try busyCall(onRetry: onRetry)
        let retried = OSAllocatedUnfairLock(initialState: false)
        onRetry.withLock {
            $0 = { writer in
                if databaseFreesUp { try? writer.database.execute("COMMIT") }
                retried.withLock { $0 = true }
            }
        }
        try writer.database.execute("BEGIN IMMEDIATE")
        try await call.talk(2, from: 9, quiet: 3.8, lastSurvey: 14.9)
        try #require(await eventually(within: 60) { retried.withLock { $0 } })
        _ = await call.recorder.isHoldingAudio()
        if !databaseFreesUp { try writer.database.execute("COMMIT") }

        call.confirm(at: 16)
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(16))
        call.confirm(at: 17)
        call.confirm(at: 18)
        call.hangUp()
        #expect(await call.report() == databaseFreesUp)
        #expect(try call.saved().count == (databaseFreesUp ? 2 : 1))
        await call.close()
    }

    @Test(arguments: [true, false])
    func soundRefusedAfterALockMakesTheReviewIncomplete(audible: Bool) async throws {
        let locked = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let call = try EndingCall(
            refuses: { heard in locked.withLock { $0.map { heard >= $0 } ?? false } }
        )
        call.input.meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        try await call.recorder.start()
        try #require(await call.startsRecording())
        call.confirm(at: 1)
        call.source.push(TestAudio.syllables(seconds: 3), startingAt: call.at(1))
        for second in 2...4 { call.confirm(at: second) }
        await call.input.refreshFilter()
        locked.withLock { $0 = call.clock.heard(at: call.at(4)) }
        call.source.push(
            audible ? TestAudio.syllables(seconds: 1) : TestAudio.silence(seconds: 1),
            startingAt: call.at(4)
        )
        call.confirm(at: 5)
        call.hangUp()
        #expect(await call.report() == !audible)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test(arguments: [true, false])
    func soundDroppedDuringTheCallMakesTheReviewIncomplete(audible: Bool) async throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        try await call.recorder.start()
        try #require(
            await eventually(within: 60) {
                await call.recorder.statusLine().contains("system recording")
            }
        )
        call.confirm(at: 1)
        call.windows.fire()
        call.source.push(
            audible ? TestAudio.syllables(seconds: 1) : TestAudio.silence(seconds: 1),
            startingAt: call.at(1)
        )
        call.confirm(at: 2)
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds == 0)
        call.confirm(at: 3)
        call.source.push(TestAudio.syllables(seconds: 3), startingAt: call.at(3))
        for second in 4...7 { call.confirm(at: second) }
        call.hangUp()
        #expect(await call.report() == !audible)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test(arguments: [true, false])
    func aShortWordBeforeAGapMakesTheReviewIncomplete(word: Bool) async throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        call.confirm(at: 0, continuing: false)
        try await call.recorder.start()
        try #require(await call.startsRecording())
        call.confirm(at: 1)
        call.source.push(
            TestAudio.syllables(seconds: word ? 0.5 : 0.06) + TestAudio.silence(seconds: 0.2),
            startingAt: call.at(1)
        )
        call.confirm(at: 2)
        await call.input.refreshFilter()
        #expect(call.input.heldSeconds == 0)
        for second in 3...4 { call.confirm(at: second) }
        call.source.push(TestAudio.syllables(seconds: 3), startingAt: call.at(4))
        for second in 5...8 { call.confirm(at: second) }
        call.hangUp()
        #expect(await call.report() == !word)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func silenceDroppedAtTheEndIsNotCalledALoss() async throws {
        let call = try EndingCall()
        try await call.talk(closing: TestAudio.silence(seconds: 0.7))
        call.clock.set(call.at(14.2))
        call.windows.fire()
        call.clock.set(call.at(15))
        call.hangUp()
        #expect(await call.report() == true)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func aShortLastWordDoesNotMakeTheNextCallIncomplete() async throws {
        let call = try EndingCall()
        try await call.talk(0.5, from: 13, lastSurvey: 14.9)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        call.confirm(at: 20, continuing: false)
        try #require(
            await eventually(within: 60) {
                await call.recorder.statusLine().contains("system recording")
            }
        )
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(20))
        call.confirm(at: 22)
        call.hangUp()
        #expect(await call.report(2) == true)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func aCallWhoseRecordingHadToStartAgainIsIncomplete() async throws {
        let call = try EndingCall()
        call.source.failStartOnce()
        try await call.talk()
        #expect(call.source.startCount == 2)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func anotherCallStartingAtOnceKeepsBothClipsApart() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        call.recorder.updateMeetingAudio(bundleID: call.next.bundleID, pid: call.next.processID)
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.survey.stopHanging()
        #expect(await call.report() == true)
        try #require(await eventually(within: 60) { call.source.isRunning })
        #expect(call.source.filters.last == .only(call.next))
        let clip = try #require(try call.saved().first)
        #expect(clip.endedAt <= call.at(14))
        #expect(clip.endedAt >= call.at(13.7))
        await call.close()
    }

    @Test func speechCutAtTheLastConfirmationIsKeptUpToItAndReported() async throws {
        let call = try EndingCall()
        try await call.talk(4.8)
        call.hangUp()
        #expect(await call.report() == false)
        let clip = try #require(try call.saved().first)
        #expect(clip.endedAt <= call.at(14))
        #expect(clip.endedAt > call.at(13.8))
        await call.close()
    }

    @Test(arguments: [true, false])
    func wordsAfterTheLastConfirmationAreCutAndReported(afterSpeech: Bool) async throws {
        let call = try EndingCall()
        try await call.talk(
            afterSpeech ? 3.7 : 0,
            quiet: afterSpeech ? 0 : 4.2,
            closing: TestAudio.syllables(seconds: 0.75)
        )
        call.hangUp()
        #expect(await call.report() == false)
        let saved = try call.saved()
        #expect(saved.count == (afterSpeech ? 1 : 0))
        #expect(saved.allSatisfy { $0.endedAt <= call.at(14) })
        await call.close()
    }

    @Test func aWindowChangeBeforeTheEndDropsWhatFollowedIt() async throws {
        let call = try EndingCall()
        try await call.talk(lastSurvey: 12)
        call.clock.set(call.at(13))
        call.windows.fire()
        call.clock.set(call.at(15))
        call.hangUp()
        #expect(await call.report() == false)
        let clip = try #require(try call.saved().first)
        #expect(clip.endedAt <= call.at(13.01))
        await call.close()
    }

    @Test func lateWordsDroppedAfterAWindowChangeAreReported() async throws {
        let call = try EndingCall()
        try await call.talk(closing: TestAudio.syllables(seconds: 0.7))
        call.clock.set(call.at(14.2))
        call.windows.fire()
        call.clock.set(call.at(15))
        call.hangUp()
        #expect(await call.report() == false)
        let clip = try #require(try call.saved().first)
        #expect(clip.endedAt >= call.at(13.7))
        #expect(clip.endedAt <= call.at(14))
        await call.close()
    }

    @Test func soundAfterTheEndIsNeverAccepted() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(13))
        call.survey.stopHanging()
        #expect(await call.report() == true)
        await call.close()
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
        #expect(call.handler.chunks.count == 1)
    }

    @Test func aCallWithoutSpeechIsComplete() async throws {
        let call = try EndingCall()
        try await call.talk(0)
        call.hangUp()
        #expect(await call.report() == true)
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func anExpiredOrMissingCallCannotBeFinished() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.clock.set(call.at(17))
        call.hangUp()
        #expect(await call.report() == false)
        call.hangUp()
        #expect(await call.report(2) == false)
        #expect(try call.saved().isEmpty)
        await call.close()
    }
}

private struct CancelledEnding {
    let call: EndingCall
    let queue: ChunkQueue
    let stream: StreamRecorder
    let generation: Int

    init(context: CaptureContext? = nil) async throws {
        let call = try EndingCall(context: context)
        self.call = call
        queue = ChunkQueue(handler: call.handler)
        stream = StreamRecorder(
            input: call.input,
            saver: AudioSegmentSaver(
                database: call.context.database,
                mediaFiles: call.context.mediaFiles,
                workFolder: call.context.dataDirectory.appendingPathComponent("direct")
            ),
            chunker: AudioChunker(
                stream: .system,
                rules: AudioRecorderOptions(streams: [.system]).rules,
                replayCut: .standard
            ),
            timing: .fast,
            speechCheck: WordsOnly(),
            isAway: { false },
            now: { [clock = call.clock] in clock.instant }
        )
        let meeting = call.input.meeting
        meeting.useManual(false)
        call.clock.set(call.at(0))
        try #require(meeting.renew(call.app))
        await stream.turnOn(sendingTo: queue)
        try #require(await stream.status().hasPrefix("recording"))
        for second in 1...14 {
            call.clock.set(call.at(Double(second)))
            try #require(meeting.renew(call.app, continuing: true))
            if second == 10 {
                call.source.push(TestAudio.syllables(seconds: 3.7), startingAt: call.at(10))
            }
            if second == 13 { await call.input.refreshFilter() }
        }
        call.clock.set(call.at(15))
        generation = meeting.generation
        try #require(call.input.finishMeeting() == generation)
    }

    func end() -> Task<Void, Never> {
        Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await stream.turnOff(keepingOpenChunk: true)
        }
    }

    func close() async {
        call.survey.stopHanging()
        call.deadline.releaseAll()
        call.input.meeting.end()
        await stream.turnOff(keepingOpenChunk: false)
        queue.finish()
        await queue.waitUntilDone()
        try? FileManager.default.removeItem(at: call.context.dataDirectory)
    }

    func expectNothingKept() async throws {
        #expect(await stream.endedMeeting(generation)?.complete == false)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await close()
        #expect(call.handler.chunks.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(2))) struct CancelledMeetingEndTests {
    enum Stop: CaseIterable, Sendable {
        case grantCleared, consentWithdrawn, savedPause, lock, lockThenUnlock, permission
        case excluded, privateWindow, appGone, delete, turnedOff
    }

    private func apply(_ stop: Stop, to ending: CancelledEnding) async {
        let call = ending.call
        switch stop {
        case .grantCleared: call.input.meeting.end()
        case .consentWithdrawn: call.input.meeting.closeEnding(generation: ending.generation)
        case .savedPause: call.control.withLock { $0.paused = true }
        case .lock: call.epoch.withLock { $0 = nil }
        case .lockThenUnlock: call.epoch.withLock { $0 = 1 }
        case .permission: call.source.setPermission(.missing("Screen Recording"))
        case .excluded: call.survey.set(AudioSilence(bundleIDs: [call.app.bundleID]))
        case .privateWindow: call.survey.set(AudioSilence(bundleIDs: [], everything: true))
        case .appGone: call.source.setApps([call.next])
        case .delete: await ending.stream.discardOpenChunk()
        case .turnedOff: await ending.stream.turnOff(keepingOpenChunk: false)
        }
    }

    @Test func aCancelledTaskStillSavesTheLastWords() async throws {
        let ending = try await CancelledEnding()
        await ending.end().value
        let result = try #require(await ending.stream.endedMeeting(ending.generation))
        #expect(result.complete)
        #expect(result.segments.count == 1)
        let saved = try ending.call.saved()
        #expect(saved.count == 1)
        let clip = try #require(saved.first)
        #expect(clip.endedAt >= ending.call.at(13.7))
        #expect(clip.endedAt <= ending.call.at(14))
        await ending.close()
        #expect(ending.call.handler.chunks.count == 1)
    }

    @Test(arguments: Stop.allCases)
    func aPrivacyStopDuringTheCheckStillDiscardsTheClip(_ stop: Stop) async throws {
        let ending = try await CancelledEnding()
        ending.call.survey.hang()
        let task = ending.end()
        try #require(await eventually(within: 60) { ending.call.survey.isWaiting })
        let stopping = Task { await apply(stop, to: ending) }
        if stop == .turnedOff {
            #expect(await eventually(within: 30) { await !ending.stream.isHoldingAudio })
        } else {
            await stopping.value
        }
        ending.call.survey.stopHanging()
        await stopping.value
        await task.value
        try await ending.expectNothingKept()
    }

    @Test(arguments: [
        Stop.grantCleared, .consentWithdrawn, .savedPause, .lock, .lockThenUnlock, .permission,
    ])
    func aPrivacyStopDuringTheSaveStillRemovesTheClip(_ stop: Stop) async throws {
        let base = try makeTestContext()
        let onSave = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let ending = try await CancelledEnding(
            context: CaptureContext(
                config: base.config,
                hardware: base.hardware,
                database: base.database,
                mediaFiles: LazyMediaFiles {
                    onSave.withLock { $0 }?()
                    return try base.mediaFiles.store()
                }
            )
        )
        onSave.withLock {
            $0 = { [call = ending.call, generation = ending.generation] in
                saves.withLock { $0 += 1 }
                switch stop {
                case .consentWithdrawn: call.input.meeting.closeEnding(generation: generation)
                case .savedPause: call.control.withLock { $0.paused = true }
                case .lock: call.epoch.withLock { $0 = nil }
                case .lockThenUnlock: call.epoch.withLock { $0 = 1 }
                case .permission: call.source.setPermission(.missing("Screen Recording"))
                default: call.input.meeting.end()
                }
            }
        }
        await ending.end().value
        #expect(saves.withLock { $0 } > 0)
        try await ending.expectNothingKept()
    }
}

struct CallStatusTests {
    @Test func theNextCallIsNotCalledRecordingUntilItsOwnSoundStarts() async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.confirm(at: 16, continuing: false)
        let starts = call.source.startCount
        #expect(
            await eventually(within: 60) {
                await call.recorder.statusLine().hasPrefix("system stopping")
            }
        )
        call.survey.finishOneAndHoldTheNext()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        #expect(call.source.startCount == starts)
        #expect(!call.source.isRunning)
        #expect(await call.recorder.statusLine().hasPrefix("system off"))
        call.survey.stopHanging()
        #expect(await call.report() == true)
        #expect(await call.startsRecording())
        #expect(call.source.startCount == starts + 1)
        await call.close()
    }
}

struct LateStartTests {
    @Test(arguments: [0, 1, 3, 4, 5])
    func aReviewSaysWhenTheFirstPrivacyCheckWasSlow(seconds: Int) async throws {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        call.survey.hang()
        call.confirm(at: 0, continuing: false)
        let recorder = call.recorder
        let start = Task { try await recorder.start() }
        guard await eventually(within: 60, { call.survey.isWaiting }) else {
            Issue.record("The first privacy check never began")
            await call.close()
            return
        }
        for second in 0..<seconds { call.confirm(at: second + 1) }
        call.survey.stopHanging()
        try await start.value
        try #require(await call.startsRecording())
        try await call.speak(afterStartingAt: seconds)
        call.hangUp()
        #expect(await call.report() == (seconds <= 3))
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test(arguments: [2, 4])
    func waitingForTheLastCallToEndCountsAsLate(seconds: Int) async throws {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.confirm(at: 20, continuing: false)
        for second in 1...seconds { call.confirm(at: 20 + second) }
        call.survey.stopHanging()
        #expect(await call.report() == true)
        try #require(await call.startsRecording())
        try await call.speak(afterStartingAt: 20 + seconds)
        call.hangUp()
        #expect(await call.report(2) == (seconds <= 3))
        #expect(try call.saved().count == 2)
        await call.close()
    }

    private func unansweredStart() async throws -> (call: EndingCall, start: Task<Void, any Error>)
    {
        let call = try EndingCall()
        call.input.meeting.useManual(false)
        call.source.holdStarts()
        call.confirm(at: 0, continuing: false)
        let recorder = call.recorder
        let start = Task { try await recorder.start() }
        guard await eventually(within: 60, { call.source.isHoldingStart }) else {
            await call.close()
            throw CocoaError(.featureUnsupported)
        }
        return (call, start)
    }

    @Test(arguments: [2, 4])
    func aReviewSaysWhenMacOSAnsweredTheStartLate(seconds: Int) async throws {
        let (call, start) = try await unansweredStart()
        for second in 1...seconds { call.confirm(at: second) }
        call.source.finishStarts()
        try await start.value
        try #require(await call.startsRecording())
        try await call.speak(afterStartingAt: seconds)
        call.hangUp()
        #expect(await call.report() == (seconds <= 3))
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func aStartThatMacOSNeverAnsweredLeavesTheReviewIncomplete() async throws {
        let (call, start) = try await unansweredStart()
        for second in 1...2 { call.confirm(at: second) }
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        call.source.finishStarts()
        try await start.value
        #expect(!call.source.isRunning)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test func aStartThatWasGivenUpAndTriedAgainLeavesTheReviewIncomplete() async throws {
        let (call, start) = try await unansweredStart()
        call.sourceDeadline.setFiresAtOnce(true)
        call.sourceDeadline.releaseAll()
        try await start.value
        call.sourceDeadline.setFiresAtOnce(false)
        call.confirm(at: 1)
        try #require(
            await eventually(within: 60) {
                await call.recorder.statusLine().hasPrefix("system waiting to retry")
            }
        )
        call.source.finishStarts()
        try #require(await call.startsRecording())
        #expect(!call.input.meeting.startedLate(call.input.meeting.generation))
        try await call.speak(afterStartingAt: 1)
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func aStartIsJudgedFromItsOwnApprovalAndNeverInCallMode() {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let permission = MeetingAudioPermission(now: { clock.instant })
        let app = ListedApp(processID: 10, bundleID: "com.example.meeting")
        clock.set(clock.wall(at: 60))
        #expect(!permission.startedLate(permission.generation))
        permission.useManual(false)
        permission.renew(app)
        let first = permission.generation
        for second in 61...64 {
            clock.set(clock.wall(at: Double(second)))
            #expect(permission.renew(app, continuing: true))
        }
        #expect(permission.startedLate(first))
        permission.end()
        permission.renew(app)
        #expect(!permission.startedLate(first))
        #expect(!permission.startedLate(permission.generation))
        clock.set(clock.wall(at: 68))
        #expect(permission.startedLate(permission.generation))
        permission.useManual(true)
        #expect(!permission.startedLate(permission.generation))
    }
}

struct PauseDuringStartTests {
    enum Moment: CaseIterable, Sendable {
        case privacyCheck, beforeTheSource, whileTheSourceStarts
    }

    @Test(arguments: Moment.allCases)
    func aPauseSavedWhileACallsSoundStartsKeepsItOff(_ moment: Moment) async throws {
        let call = try EndingCall()
        let (control, source, first) = (call.control, call.source, call.at(0))
        call.input.meeting.useManual(false)
        switch moment {
        case .privacyCheck: call.survey.hang()
        case .beforeTheSource: source.holdStarts()
        case .whileTheSourceStarts:
            source.onNextStart {
                control.withLock { $0.paused = true }
                source.push(TestAudio.syllables(seconds: 3), startingAt: first)
            }
        }
        call.confirm(at: 0, continuing: false)
        #expect(call.input.meeting.approvedApp == call.app)
        let recorder = call.recorder
        let start = Task { try await recorder.start() }
        if moment != .whileTheSourceStarts {
            let isWaiting = await eventually(within: 60) {
                moment == .privacyCheck ? call.survey.isWaiting : source.isHoldingStart
            }
            #expect(isWaiting)
            control.withLock { $0.paused = true }
            call.survey.stopHanging()
            source.finishStarts()
        }
        try await start.value
        #expect(
            await eventually(within: 60) {
                call.input.meeting.approvedApp == nil && !source.isRunning
            }
        )
        control.withLock { $0.paused = false }
        #expect(await !eventually(within: 0.3) { source.isRunning })
        #expect(source.startCount == (moment == .whileTheSourceStarts ? 1 : 0))
        call.hangUp()
        #expect(await call.report() == false)
        #expect(try call.saved().isEmpty)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }
}

struct StuckCheckTests {
    enum Stop: CaseIterable, Sendable {
        case pause, savedPause, lock, lockThenUnlock, stopNotes, sleep, quit
        case permission, excluded, privateWindow, privateBrowser, appGone, callEnds
        case noLongerConfirmed
    }

    private func nextCallDuringAStuckCheck() async throws -> EndingCall {
        let call = try EndingCall()
        try await call.talk()
        call.survey.hang()
        call.hangUp()
        try #require(await eventually(within: 60) { call.survey.isWaiting })
        call.deadline.setFiresAtOnce(true)
        call.deadline.releaseAll()
        #expect(await call.report() == false)
        call.deadline.setFiresAtOnce(false)
        call.confirm(at: 20, continuing: false)
        try #require(await waits(call))
        return call
    }

    private func waits(_ call: EndingCall) async -> Bool {
        await eventually(within: 60) {
            await call.recorder.statusLine().hasPrefix("system waiting to retry")
        }
    }

    private func finishTheStuckCheck(of call: EndingCall) async throws {
        call.survey.stopHanging()
        let input = call.input
        try #require(
            await eventually(within: 60) {
                input.lock.withLock { !input.surveyCalls.anyOverdue }
            }
        )
    }

    @Test func aCallThatStartsDuringAStuckCheckIsHeardOnceTheCheckEnds() async throws {
        let call = try await nextCallDuringAStuckCheck()
        #expect(call.input.meeting.approvedApp == call.app)
        #expect(!call.source.isRunning)
        let (starts, surveys) = (call.source.startCount, call.source.listingCount)
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(20))
        for second in 21...23 {
            call.clock.set(call.at(Double(second)))
            #expect(
                call.recorder.updateMeetingAudio(
                    bundleID: call.app.bundleID,
                    pid: call.app.processID,
                    continuing: true
                )
            )
        }
        #expect(call.source.startCount == starts)
        try await finishTheStuckCheck(of: call)
        try #require(await call.startsRecording())
        #expect(call.source.startCount == starts + 1)
        #expect(call.source.listingCount == surveys + 1)
        call.source.push(Array(repeating: 0.5, count: 16_000), startingAt: call.at(21))
        call.confirm(at: 24)
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(24))
        call.confirm(at: 26)
        call.hangUp()
        #expect(await call.report(2) == false)
        let saved = try call.saved()
        #expect(saved.count == 1)
        #expect(saved.allSatisfy { $0.startedAt >= call.at(23) })
        await call.close()
        #expect(call.handler.chunks.count == 1)
        #expect(!call.handler.chunks.flatMap(\.samples).contains(0.5))
    }

    @Test(arguments: Stop.allCases)
    func aPrivacyStopDuringTheWaitKeepsTheCallSilent(_ stop: Stop) async throws {
        let call = try await nextCallDuringAStuckCheck()
        let starts = call.source.startCount
        switch stop {
        case .pause: await call.recorder.apply(RecordingState(paused: true))
        case .savedPause: call.control.withLock { $0.paused = true }
        case .lock: call.epoch.withLock { $0 = nil }
        case .lockThenUnlock: call.epoch.withLock { $0 = 1 }
        case .stopNotes: call.recorder.endMeetingAudio()
        case .sleep: await call.recorder.setAsleep(true, start: 1)
        case .quit: await call.recorder.stop()
        case .permission: call.source.setPermission(.missing("Screen Recording"))
        case .excluded: call.survey.set(AudioSilence(bundleIDs: [call.app.bundleID]))
        case .privateWindow: call.survey.set(AudioSilence(bundleIDs: [], everything: true))
        case .privateBrowser: call.survey.set(call.privateBrowser)
        case .noLongerConfirmed: call.clock.set(call.at(22.6))
        case .appGone: call.source.setApps([call.next])
        case .callEnds:
            call.hangUp()
            #expect(await call.report(2) == false)
        }
        try await finishTheStuckCheck(of: call)
        #expect(await !eventually(within: 0.6) { call.source.startCount > starts })
        #expect(!call.source.isRunning)
        #expect(try call.saved().isEmpty)
        #expect(try call.files() == 0)
        await call.close()
        #expect(call.handler.chunks.isEmpty)
    }

    @Test func aCallWithAMissedStartIsIncompleteEvenWithoutLostSound() async throws {
        let call = try await nextCallDuringAStuckCheck()
        try await finishTheStuckCheck(of: call)
        try #require(await call.startsRecording())
        #expect(!call.input.meeting.startedLate(call.input.meeting.generation))
        try await call.speak(afterStartingAt: 20)
        call.hangUp()
        #expect(await call.report(2) == false)
        #expect(try call.saved().count == 1)
        await call.close()
    }

    @Test func anotherCallDuringTheWaitIsTheOnlyOneHeard() async throws {
        let call = try await nextCallDuringAStuckCheck()
        let before = call.source.filters.count
        call.clock.set(call.at(21))
        #expect(
            call.recorder.updateMeetingAudio(
                bundleID: call.next.bundleID,
                pid: call.next.processID,
                continuing: false
            )
        )
        try await finishTheStuckCheck(of: call)
        let (input, next) = (call.input, call.next)
        try #require(
            await eventually(within: 60) {
                input.lock.withLock { input.appliedFilter == .only(next) }
            }
        )
        #expect(call.source.filters.dropFirst(before).allSatisfy { $0 == .only(next) })
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func callModeDuringTheWaitReplacesTheCall() async throws {
        let call = try await nextCallDuringAStuckCheck()
        let before = call.source.filters.count
        call.control.withLock { $0.callMode = true }
        await call.recorder.apply(RecordingState(callMode: true))
        #expect(call.input.meeting.approvedApp == nil)
        try await finishTheStuckCheck(of: call)
        let source = call.source
        try #require(await eventually(within: 60) { source.isRunning })
        #expect(!source.filters.dropFirst(before).contains(.only(call.app)))
        #expect(try call.saved().isEmpty)
        await call.close()
    }

    @Test func aDeleteDuringTheWaitStillLetsTheCallBeHeardAfterwards() async throws {
        let call = try await nextCallDuringAStuckCheck()
        await call.recorder.discardBuffered()
        try await finishTheStuckCheck(of: call)
        try #require(await call.startsRecording())
        call.source.push(TestAudio.syllables(seconds: 2), startingAt: call.at(20))
        call.confirm(at: 22)
        call.hangUp()
        #expect(await call.report(2) == false)
        #expect(try call.saved().count == 1)
        await call.close()
    }
}

struct MeetingClipTests {
    private let end = ContinuousClock.now
    private let rate = Int(TestAudio.rate)

    private func cut(after seconds: Double, gap: Double = 0, rest: Int = 0) -> [Int?] {
        let split = min(seconds, 0)
        let clip = MeetingClip(
            chunk: AudioChunk(
                stream: .system,
                startedAt: Date(),
                samples: TestAudio.tone(seconds: 3)
            ),
            outcome: nil,
            heard: [
                HeardPiece(from: end - .seconds(10), until: end + .seconds(split)),
                HeardPiece(from: end + .seconds(split + gap), until: end + .seconds(seconds)),
            ],
            samplesAfter: rest
        )
        let result = clip.ending(by: end, shortest: 1)
        return [result.chunk?.samples.count, result.cut.count]
    }

    @Test func aClipIsCutAtTheEndOfTheCall() {
        #expect(cut(after: 0) == [3 * rate, 0])
        #expect(cut(after: -1) == [3 * rate, 0])
        #expect(cut(after: 1) == [2 * rate, rate])
        #expect(cut(after: 1.5, gap: 0.5) == [2 * rate, rate])
        #expect(cut(after: 1.5, rest: rate / 2) == [2 * rate, rate])
        #expect(cut(after: 0.5, rest: rate) == [3 * rate, 0])
        #expect(cut(after: 2.5) == [nil, 3 * rate])
        #expect(cut(after: 3) == [nil, 3 * rate])
    }
}
