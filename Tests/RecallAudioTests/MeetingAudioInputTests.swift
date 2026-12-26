import Foundation
import RecallCore
import RecallStorage
import Testing
import os

@testable import RecallAudio

struct MeetingAudioInputTests {
    private let app = ListedApp(processID: 10, bundleID: "com.example.meeting")
    private let other = ListedApp(processID: 20, bundleID: "com.example.player")
    private let patient = SurveyDeadline(timeout: .seconds(60))

    @Test func positivelyIncludesOnlyApprovedIdentity() async throws {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app, other])
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        try await input.start(onSamples: { _ in }, onStop: { _ in })
        #expect(source.filters == [.only(app)])
        let generation = input.bufferedGeneration
        input.meeting.end()
        #expect(!input.allowsBufferedAudio(generation: generation))
        await input.stop()
        #expect(!source.isRunning)
    }

    @Test func missingOrExcludedAppNeverFallsBackToAllApps() async throws {
        let clock = TestClock(Date())
        for excluded in [false, true] {
            let source = FakeSystemAudioSource(apps: excluded ? [app, other] : [other])
            let bundleID = app.bundleID
            let input = SystemAudioInput(
                silencedApps: { AudioSilence(bundleIDs: excluded ? [bundleID] : []) },
                source: source,
                runningApps: { source.listed },
                now: { clock.instant },
                refreshInterval: nil,
                deadline: patient,
                sourceDeadline: patient
            )
            input.meeting.useManual(false)
            input.meeting.renew(app)
            do {
                try await input.start(onSamples: { _ in }, onStop: { _ in })
            } catch is CancellationError {}
            #expect(!source.filters.contains { if case .leavingOut = $0 { true } else { false } })
            #expect(input.meeting.approvedApp == nil)
            await input.stop()
        }
    }

    @Test func parentExclusionBlocksTheApprovedChildButAllowsItsSibling() async throws {
        let child = ListedApp(processID: 11, bundleID: "com.example.Meeting.helper")
        let sibling = ListedApp(processID: 12, bundleID: "com.example.meetingKit")
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: [app.bundleID]))
        rig.source.setApps([child, sibling])
        rig.input.meeting.renew(child)
        try await rig.recorder.start()
        #expect(rig.source.filters.isEmpty)
        #expect(rig.input.meeting.approvedApp == nil)

        rig.input.meeting.renew(sibling)
        await rig.recorder.apply(RecordingState())
        #expect(rig.source.filters == [.only(sibling)])
        _ = await rig.finish()
    }

    @Test func interruptionRevokesBeforeRetry() async throws {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app])
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        try await input.start(onSamples: { _ in }, onStop: { _ in })
        let generation = input.bufferedGeneration
        source.interrupt()
        #expect(!input.allowsBufferedAudio(generation: generation))
        #expect(input.meeting.approvedApp == nil)
        await input.stop()
    }
}

extension MeetingAudioInputTests {
    @Test(arguments: [true, false])
    func onlyACoveredBrowserCallUsesTheCallsOwnPrivacyCheck(covered: Bool) async throws {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app, other])
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: [], everything: true, reason: "ordinary") },
            silencedAppsInBrowserCall: {
                AudioSilence(bundleIDs: [], everything: $0 != app.bundleID || $1 != app.processID)
            },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        input.meeting.useManual(false)
        input.meeting.renew(app, includingPrivateWindows: covered)
        #expect(input.meeting.includesPrivateWindows(input.meeting.generation) == covered)
        do {
            try await input.start(onSamples: { _ in }, onStop: { _ in })
        } catch is CancellationError {}
        #expect(source.filters.contains(.only(app)) == covered)
        #expect((input.meeting.approvedApp == app) == covered)
        await input.stop()
    }

    @Test func aBlockedSiteThrowsAwayWhatWaitedAndEndsTheCallForGood() async throws {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app], heard: { clock.heard(at: $0) })
        let survey = FakeSurvey(AudioSilence(bundleIDs: []))
        let saved = OSAllocatedUnfairLock<[ContinuousClock.Instant]>(initialState: [])
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: [], everything: true) },
            silencedAppsInBrowserCall: { _, _ in await survey.answer() },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        func go(to second: Double, approved: Bool = true) {
            clock.set(clock.wall(at: second))
            if approved { input.meeting.renew(app, includingPrivateWindows: true) }
        }
        input.meeting.useManual(false)
        input.meeting.renew(app, includingPrivateWindows: true)
        try await input.start(
            onSamples: { piece in
                saved.withLock { $0.append(piece.heardAt) }
            },
            onStop: { _ in }
        )
        for second in 1...4 {
            go(to: Double(second))
            await input.refreshFilter()
        }
        source.play([app.processID: 0.2], seconds: 1, from: clock.wall(at: 4))
        go(to: 5.5)
        await input.refreshFilter()
        let clean = saved.withLock { $0 }
        #expect(!clean.isEmpty)
        source.play([app.processID: 0.2], seconds: 1, from: clock.wall(at: 5.5))
        go(to: 7)
        #expect(input.heldSeconds > 0)
        survey.set(AudioSilence(bundleIDs: [], everything: true, reason: "a blocked site"))
        await input.refreshFilter()
        #expect(input.heldSeconds == 0)
        #expect(input.meeting.approvedApp == nil)
        survey.set(AudioSilence(bundleIDs: []))
        go(to: 8, approved: false)
        source.play([app.processID: 0.2], seconds: 1, from: clock.wall(at: 8))
        go(to: 10, approved: false)
        await input.refreshFilter()
        #expect(saved.withLock { $0 } == clean)
        #expect(!input.meeting.renew(app, continuing: true, includingPrivateWindows: true))
        await input.stop()
    }

    @Test(arguments: [true, false], [true, false])
    func aCheckWithoutAnAnswerEndsOnlyACallWithoutCover(covered: Bool, timesOut: Bool)
        async throws
    {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app], heard: { clock.heard(at: $0) })
        let survey = FakeSurvey(AudioSilence(bundleIDs: []))
        let timer = TestTimer()
        let saved = OSAllocatedUnfairLock<[ContinuousClock.Instant]>(initialState: [])
        let input = SystemAudioInput(
            silencedApps: { await survey.answer() },
            silencedAppsInBrowserCall: { _, _ in await survey.answer() },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: SurveyDeadline(sleep: { _ in await timer.wait() }),
            sourceDeadline: patient
        )
        func go(to second: Double) {
            clock.set(clock.wall(at: second))
            input.meeting.renew(app, continuing: second > 0, includingPrivateWindows: covered)
        }
        input.meeting.useManual(false)
        go(to: 0)
        try await input.start(
            onSamples: { piece in
                saved.withLock { $0.append(piece.heardAt) }
            },
            onStop: { _ in }
        )
        for second in 1...4 {
            go(to: Double(second))
            await input.refreshFilter()
        }
        source.play([app.processID: 0.2], seconds: 1, from: clock.wall(at: 4))
        go(to: 5.5)
        if timesOut {
            survey.hang()
            let look = Task { await input.refreshFilter() }
            #expect(await eventually { survey.isWaiting })
            timer.releaseAll()
            await look.value
            survey.stopHanging()
            #expect(
                await eventually { input.lock.withLock { !input.surveyCalls.anyOverdue } }
            )
        } else {
            survey.set(AudioSilence(bundleIDs: [], everything: true, wasNotChecked: true))
            await input.refreshFilter()
            survey.set(AudioSilence(bundleIDs: []))
        }
        #expect(input.heldSeconds == 0)
        #expect(saved.withLock { $0.isEmpty })
        #expect((input.meeting.approvedApp == app) == covered)
        source.play([app.processID: 0.2], seconds: 1, from: clock.wall(at: 5.5))
        go(to: 7)
        await input.refreshFilter()
        #expect(saved.withLock { !$0.isEmpty } == covered)
        #expect((input.meeting.approvedApp == app) == covered)
        timer.setFiresAtOnce(true)
        timer.releaseAll()
        await input.stop()
    }

    @Test func aCoverNeverOutlivesItsOwnApproval() {
        let clock = TestClock(Date())
        let meeting = MeetingAudioPermission(now: { clock.instant })
        #expect(!meeting.includesPrivateWindows(meeting.generation))
        meeting.useManual(false)
        meeting.renew(app, includingPrivateWindows: true)
        let covered = meeting.generation
        #expect(meeting.includesPrivateWindows(covered))
        #expect(!meeting.renew(app, continuing: true))
        meeting.renew(app)
        #expect(meeting.generation != covered)
        #expect(!meeting.includesPrivateWindows(covered))
        #expect(!meeting.includesPrivateWindows(meeting.generation))
        meeting.renew(app, includingPrivateWindows: true)
        let ending = meeting.finish()
        #expect(ending.map(meeting.includesPrivateWindows) == true)
        meeting.setSuspended(true, discarding: true)
        #expect(ending.map(meeting.includesPrivateWindows) == false)
        meeting.setSuspended(false, discarding: false)
        meeting.renew(other, includingPrivateWindows: true)
        meeting.useManual(true)
        #expect(!meeting.includesPrivateWindows(meeting.generation))
    }

    @Test func automaticAndManualModesShareOneSource() async throws {
        let rig = try SystemAudioRig(withMic: true, silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app, other])
        try await rig.recorder.start()
        rig.recorder.updateMeetingAudio(bundleID: app.bundleID, pid: app.processID)
        await rig.recorder.apply(RecordingState())
        try #require(
            await eventually {
                await rig.recorder.statusLine().contains("system recording")
            }
        )
        #expect(rig.source.filters.last == .only(app))
        let automaticStarts = rig.source.startCount
        await rig.recorder.apply(RecordingState(callMode: true))
        #expect(
            await eventually {
                rig.source.isRunning && rig.source.startCount == automaticStarts + 1
            }
        )
        #expect(rig.source.filters.last == .leavingOut([]))
        rig.recorder.endMeetingAudio()
        await rig.recorder.apply(RecordingState(callMode: true))
        #expect(rig.source.startCount == automaticStarts + 1)
        #expect(rig.source.isRunning)
        _ = await rig.finish()
    }

    @Test func expiryDropsHeldAudioEvenWithoutRecorderReconciliation() async throws {
        let clock = TestClock(Date())
        let source = FakeSystemAudioSource(apps: [app], heard: { clock.heard(at: $0) })
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        try await input.start(
            onSamples: { _ in Issue.record("Expired audio was released") },
            onStop: { _ in }
        )
        source.play([app.processID: 0.2], seconds: 0.1, from: clock.now)
        #expect(input.heldSeconds > 0)
        clock.set(clock.wall(at: 3))
        await input.refreshFilter()
        #expect(input.heldSeconds == 0)
        await input.stop()
    }
}

private final class BlockedMeetingSource: SystemAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    let base: FakeSystemAudioSource
    let listingTimer: TestTimer?
    let startTimer = TestTimer()
    let stopTimer = TestTimer()
    private var starting = false
    private var stopping = false

    init(app: ListedApp, listingTimer: TestTimer? = nil, clock: TestClock = TestClock(Date())) {
        self.listingTimer = listingTimer
        base = FakeSystemAudioSource(apps: [app], heard: { clock.heard(at: $0) })
    }

    var hasStarted: Bool { lock.withLock { starting } }
    var hasStopped: Bool { lock.withLock { stopping } }
    func permission() -> AudioPermission { base.permission() }

    func listedApps(session: Int) async throws -> [ListedApp] {
        let apps = try await base.listedApps(session: session)
        await listingTimer?.wait()
        return apps
    }

    func start(
        session: Int,
        filter: SystemAudioFilter,
        authorized: @escaping @Sendable () -> Bool,
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        lock.withLock { starting = true }
        await startTimer.wait()
        try await base.start(session: session, filter: filter, onSamples: onSamples, onStop: onStop)
    }

    func update(session: Int, filter: SystemAudioFilter) async throws {
        try await base.update(session: session, filter: filter)
    }

    func stop(session: Int) async {
        if hasStarted {
            lock.withLock { stopping = true }
            await stopTimer.wait()
        }
        await base.stop(session: session)
    }
}

extension MeetingAudioInputTests {
    @Test(arguments: [false, true])
    func revocationDuringListingSkipsPrivacyQuery(denied: Bool) async throws {
        let timer = TestTimer()
        let source = BlockedMeetingSource(app: app, listingTimer: timer)
        source.startTimer.setFiresAtOnce(true)
        source.stopTimer.setFiresAtOnce(true)
        let clock = TestClock(Date())
        let input = SystemAudioInput(
            silencedApps: {
                Issue.record("Queried privacy after revocation")
                return AudioSilence(bundleIDs: [])
            },
            source: source,
            runningApps: { source.base.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        let start = Task { try await input.start(onSamples: { _ in }, onStop: { _ in }) }
        #expect(await eventually { source.base.listingCount == 1 })
        if denied {
            source.base.setPermission(.missing("Screen Recording"))
        } else {
            input.meeting.end()
            source.base.onNextPermissionCheck {
                Issue.record("Checked permission after revocation")
            }
        }
        timer.setFiresAtOnce(true)
        timer.releaseAll()
        do {
            try await start.value
            Issue.record("Started after revocation")
        } catch is CancellationError {}
        #expect(!source.hasStarted)
        #expect(input.meeting.approvedApp == nil)
    }

    @Test func revocationRemainsClosedWhileStartAndStopAreBlocked() async throws {
        let clock = TestClock(Date())
        let source = BlockedMeetingSource(app: app)
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.base.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: patient,
            sourceDeadline: patient
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        let generation = input.bufferedGeneration
        let start = Task {
            do {
                try await input.start(
                    onSamples: { _ in Issue.record("Revoked audio delivered") },
                    onStop: { _ in }
                )
                Issue.record("Revoked start succeeded")
            } catch is CancellationError {}
        }
        #expect(await eventually { source.hasStarted })
        input.meeting.end()
        #expect(!input.allowsBufferedAudio(generation: generation))
        source.startTimer.setFiresAtOnce(true)
        source.startTimer.releaseAll()
        #expect(await eventually { source.hasStopped })
        #expect(!input.allowsBufferedAudio(generation: generation))
        source.stopTimer.setFiresAtOnce(true)
        source.stopTimer.releaseAll()
        try await start.value
    }
}

extension MeetingAudioInputTests {
    @Test func pauseRevokesAndStopsMicBeforeBlockedSystemStopReturns() async throws {
        let source = BlockedMeetingSource(app: app)
        source.startTimer.setFiresAtOnce(true)
        let deadline = TestTimer()
        defer {
            deadline.setFiresAtOnce(true)
            deadline.releaseAll()
            source.stopTimer.setFiresAtOnce(true)
            source.stopTimer.releaseAll()
        }
        let clock = TestClock(Date())
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.base.listed },
            now: { clock.instant },
            refreshInterval: nil,
            sourceDeadline: SurveyDeadline(sleep: { _ in await deadline.wait() })
        )
        let mic = FakeAudioInput()
        let recorder = AudioRecorder(
            context: try makeTestContext(),
            chunkHandler: CollectingHandler(),
            inputs: [.mic: mic, .system: input],
            options: AudioRecorderOptions(),
            watchesSleep: false
        )
        input.meeting.renew(app)
        try await recorder.start()
        #expect(mic.isRunning)
        #expect(source.base.isRunning)
        let generation = input.bufferedGeneration
        let pause = Task { await recorder.apply(RecordingState(paused: true)) }
        #expect(await eventually(within: 30) { source.hasStopped })
        #expect(await eventually(within: 30) { !mic.isRunning })
        #expect(source.base.isRunning)
        #expect(!input.allowsBufferedAudio(generation: generation))
        source.stopTimer.setFiresAtOnce(true)
        source.stopTimer.releaseAll()
        await pause.value
        #expect(!source.base.isRunning)
        await recorder.stop()
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedManualTailDrainsOnceOrIsDiscardedOnPause(pause: Bool, restart: Bool)
        async throws
    {
        try await checkManualTail(pause: pause, restart: restart, quickUnlock: false)
    }

    @Test(arguments: [false, true])
    func quickUnlockDuringManualDrainKeepsOnlyAuthorizedTail(pause: Bool) async throws {
        try await checkManualTail(pause: pause, restart: false, quickUnlock: true)
    }

    private func checkManualTail(pause: Bool, restart: Bool, quickUnlock: Bool) async throws {
        let clock = TestClock(Date())
        let source = BlockedMeetingSource(app: app, clock: clock)
        source.startTimer.setFiresAtOnce(true)
        let deadline = TestTimer()
        defer {
            deadline.setFiresAtOnce(true)
            deadline.releaseAll()
            source.stopTimer.setFiresAtOnce(true)
            source.stopTimer.releaseAll()
        }
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.base.listed },
            now: { clock.instant },
            refreshInterval: nil,
            sourceDeadline: SurveyDeadline(sleep: { _ in await deadline.wait() })
        )
        let mic = FakeAudioInput()
        let handler = CollectingHandler()
        let context = try makeTestContext()
        defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
        let recorder = AudioRecorder(
            context: context,
            chunkHandler: handler,
            inputs: [.mic: mic, .system: input],
            options: AudioRecorderOptions(keepsSilence: true),
            watchesSleep: false,
            now: { clock.instant }
        )
        await recorder.apply(RecordingState(callMode: true))
        try await recorder.start()
        try #require(mic.isRunning)
        let tail = TestAudio.tone(seconds: 2)
        source.base.push(tail, startingAt: clock.now)
        clock.set(clock.wall(at: 3))
        await input.refreshFilter()
        try #require(await eventually(within: 30) { await recorder.isHoldingAudio() })
        source.base.interrupt()
        try #require(await eventually(within: 30) { source.hasStopped })
        let applied = OSAllocatedUnfairLock(initialState: false)
        let generation = input.bufferedGeneration
        let isPauseDone = OSAllocatedUnfairLock(initialState: false)
        let changes = Task {
            var pausing: Task<Void, Never>?
            await recorder.apply(RecordingState())
            #expect(input.meeting.isManual)
            #expect(mic.isRunning)
            if quickUnlock {
                var away = RecordingState()
                away.isAway = true
                await recorder.apply(away)
                await recorder.apply(RecordingState())
                #expect(!input.meeting.allows(generation))
                #expect(input.allowsBufferedAudio(generation: generation))
            }
            if pause {
                input.meeting.renew(app)
                pausing = Task {
                    await recorder.apply(RecordingState(paused: true))
                    isPauseDone.withLock { $0 = true }
                }
                #expect(
                    await eventually(within: 30) {
                        guard !mic.isRunning, input.meeting.approvedApp == nil else { return false }
                        return await !recorder.isHoldingAudio()
                    }
                )
                #expect(!input.allowsBufferedAudio(generation: generation))
                #expect(!isPauseDone.withLock { $0 })
            }
            if restart {
                await recorder.apply(RecordingState(callMode: true))
                await recorder.apply(RecordingState())
                await recorder.apply(RecordingState(callMode: true))
                #expect(mic.isRunning)
            }
            applied.withLock { $0 = true }
            if !pause && !restart { await recorder.stop() }
            await pausing?.value
        }
        #expect(await eventually(within: 60) { applied.withLock { $0 } })
        if !pause && !restart {
            #expect(await eventually(within: 30) { !mic.isRunning })
        }
        #expect(
            await eventually(within: 30) {
                await recorder.statusLine().contains("system still closing")
            }
        )
        #expect(!source.base.isRunning)
        #expect(handler.chunks.isEmpty)
        source.stopTimer.setFiresAtOnce(true)
        source.stopTimer.releaseAll()
        await changes.value
        #expect(isPauseDone.withLock { $0 } == pause)
        if restart {
            #expect(
                await eventually {
                    await recorder.statusLine().contains("system recording")
                }
            )
            #expect(source.base.isRunning)
        }
        if restart || pause { await recorder.stop() }
        #expect(input.meeting.isManual == restart)
        #expect(source.base.startCount == (restart ? 2 : 1))
        #expect(mic.startCount == (quickUnlock || (restart && pause) ? 2 : 1))
        if quickUnlock { #expect(!input.allowsBufferedAudio(generation: generation)) }
        await recorder.waitForChunkHandler()
        let saved = try context.database.audioSegments.segments(
            from: .distantPast,
            to: .distantFuture
        )
        #expect(saved.map(\.stream) == (pause ? [] : [.system]))
        if pause {
            #expect(handler.chunks.isEmpty)
        } else {
            #expect(handler.chunks.count == 1)
            #expect(handler.chunks.first?.samples == tail)
        }
    }

    @Test func manualTailDrainsOnceAndRevokedAutomaticTailIsDiscarded() async throws {
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app])
        await rig.recorder.apply(RecordingState(callMode: true))
        try await rig.recorder.start()
        let manual = TestAudio.tone(seconds: 2)
        rig.source.push(manual, startingAt: rig.at(0))
        await rig.survey(at: 2)
        rig.input.meeting.renew(app)
        await rig.recorder.apply(RecordingState())
        try #require(
            await eventually {
                guard rig.source.filters.last == .only(app) else { return false }
                return await rig.recorder.statusLine().contains("system recording")
            }
        )
        rig.source.play([app.processID: 0.3], seconds: 2, from: rig.at(2))
        await rig.survey(at: 4)
        #expect(await eventually { await rig.recorder.isHoldingAudio() })
        rig.recorder.endMeetingAudio()
        let chunks = await rig.finish()
        #expect(chunks.count == 1)
        #expect(chunks.first?.samples == manual)
    }

    @Test func staleStartCannotBorrowItsReplacementPermission() async throws {
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app, other])
        rig.input.meeting.useManual(false)
        rig.input.meeting.renew(app)
        let stale = rig.input.bufferedGeneration
        rig.input.meeting.renew(other)
        do {
            try await rig.input.start(generation: stale, onSamples: { _ in }, onStop: { _ in })
            Issue.record("A stale start opened the replacement stream")
        } catch is CancellationError {}
        #expect(rig.source.listingCount == 0)
        #expect(rig.input.meeting.approvedApp == other)
        try await rig.recorder.start()
        #expect(rig.source.filters == [.only(other)])
        _ = await rig.finish()
    }

    @Test(arguments: [false, true])
    func replacementBeforeStartOrDuringSurveyRecordsTheNewApp(duringSurvey: Bool) async throws {
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app])
        rig.input.meeting.renew(app)
        let replacement = other
        let change: @Sendable () -> Void = {
            rig.source.setApps([replacement])
            rig.input.meeting.renew(replacement)
        }
        if duringSurvey {
            rig.survey.onNextAnswer(change)
        } else {
            rig.source.onNextPermissionCheck(change)
        }
        try await rig.recorder.start()
        #expect(rig.source.filters == [.only(replacement)])
        for second in stride(from: 0, to: 30, by: 2) {
            rig.input.meeting.renew(replacement)
            rig.source.play([replacement.processID: 0.3], seconds: 2, from: rig.at(Double(second)))
            {
                $0.isMultiple(of: 2) ? -0.3 : 0
            }
            await rig.survey(at: Double(second + 2))
        }
        #expect(await eventually { !rig.handler.chunks.isEmpty })
        let chunks = await rig.finish()
        #expect(chunks.flatMap(\.samples).count == 30 * Int(TestAudio.rate))
    }

    @Test(arguments: [false, true])
    func denialOrExpiryDuringStartStopsSurveysUntilRenewal(expired: Bool) async throws {
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app])
        rig.input.meeting.renew(app)
        rig.survey.onNextAnswer {
            if expired {
                rig.clock.set(rig.at(3))
            } else {
                rig.source.setPermission(.missing("Screen Recording"))
            }
        }
        try await rig.recorder.start()
        #expect(await rig.recorder.statusLine() == "system off, 0 clips saved")
        #expect(rig.input.meeting.approvedApp == nil)
        #expect(!rig.source.isRunning)
        await rig.recorder.apply(RecordingState())
        await rig.input.refreshFilter()
        #expect(rig.source.listingCount == 1)
        rig.source.setPermission(.granted)
        rig.input.meeting.renew(app)
        await rig.recorder.apply(RecordingState())
        #expect(rig.source.filters == [.only(app)])
        _ = await rig.finish()
    }

    @Test(arguments: [false, true])
    func queuedRetryRechecksConsentBeforeListing(expired: Bool) async throws {
        let source = FakeSystemAudioSource(apps: [app])
        let clock = TestClock(Date())
        let retries = TestTimer()
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil
        )
        let recorder = AudioRecorder(
            context: try makeTestContext(),
            chunkHandler: CollectingHandler(),
            inputs: [.system: input],
            options: AudioRecorderOptions(streams: [.system]),
            timing: RetryTiming(wait: { _ in await retries.wait() }),
            watchesSleep: false
        )
        source.failStartOnce()
        input.meeting.renew(app)
        try await recorder.start()
        #expect(await recorder.statusLine().contains("waiting to retry"))
        if expired {
            clock.set(clock.wall(at: 3))
        } else {
            source.setPermission(.missing("Screen Recording"))
        }
        retries.setFiresAtOnce(true)
        retries.releaseAll()
        #expect(
            await eventually {
                await recorder.statusLine() == "system off, 0 clips saved"
            }
        )
        #expect(source.listingCount == 1)
        #expect(!source.isRunning)
        await recorder.stop()
    }

    @Test(arguments: [false, true], [false, true])
    func deniedOrExpiredActiveLeaseStopsBeforeAnotherListing(expired: Bool, onSample: Bool)
        async throws
    {
        let rig = try SystemAudioRig(silence: AudioSilence(bundleIDs: []))
        rig.source.setApps([app])
        rig.input.meeting.renew(app)
        try await rig.recorder.start()
        #expect(rig.source.isRunning)
        if expired {
            rig.clock.set(rig.at(3))
        } else {
            rig.source.setPermission(.missing("Screen Recording"))
        }
        if onSample {
            rig.source.play([app.processID: 0.3], seconds: 0.1, from: rig.clock.now)
        } else {
            await rig.input.refreshFilter()
        }
        #expect(
            await eventually {
                await rig.recorder.statusLine() == "system off, 0 clips saved"
            }
        )
        #expect(!rig.source.isRunning)
        await rig.input.refreshFilter()
        #expect(rig.source.listingCount == 1)
        _ = await rig.finish()
    }
}
