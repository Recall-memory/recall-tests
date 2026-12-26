import Foundation
import RecallCore
import RecallStorage
import Testing
import os

@testable import RecallAudio

private let meetingApp = ListedApp(processID: 41, bundleID: "test.meeting")
private let firstApp = ListedApp(processID: 42, bundleID: "test.first")
private let secondApp = ListedApp(processID: 43, bundleID: "test.second")

private actor RestartSource: SystemAudioSource {
    nonisolated let base = FakeSystemAudioSource(apps: [meetingApp, firstApp, secondApp])
    nonisolated let gate = TestTimer()
    private let failFirst: Bool
    private var denyOnUpdate = false

    func denyOnNextUpdate() {
        denyOnUpdate = true
    }

    private var samples: [@Sendable (AudioSamples) -> Void] = []
    private var stops: [@Sendable (String) -> Void] = []
    private(set) var starts: [Int] = []
    private(set) var initial: [SystemAudioFilter] = []
    private(set) var updates: [Int] = []
    private(set) var filters: [SystemAudioFilter] = []
    private(set) var peak = 0
    private(set) var active = 0

    init(failFirst: Bool) {
        self.failFirst = failFirst
    }

    nonisolated func permission() -> AudioPermission { base.permission() }

    private var afterListing: (@Sendable () -> Void)?
    private var afterStop: (@Sendable () -> Void)?

    func onNextListing(_ action: @escaping @Sendable () -> Void) {
        afterListing = action
    }

    func onNextStop(_ action: @escaping @Sendable () -> Void) {
        afterStop = action
    }

    func listedApps(session: Int) async throws -> [ListedApp] {
        let apps = try await base.listedApps(session: session)
        afterListing?()
        afterListing = nil
        return apps
    }

    func start(
        session: Int,
        filter: SystemAudioFilter,
        authorized: @escaping @Sendable () -> Bool,
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        starts.append(session)
        initial.append(filter)
        samples.append(onSamples)
        stops.append(onStop)
    }

    func stop(session: Int) async {
        afterStop?()
        afterStop = nil
    }

    func update(session: Int, filter: SystemAudioFilter) async throws {
        active += 1
        peak = max(peak, active)
        updates.append(session)
        filters.append(filter)
        defer { active -= 1 }
        if denyOnUpdate {
            base.setPermission(.missing("synthetic"))
            denyOnUpdate = false
        }
        if updates.count == 1 {
            let timeout = Task {
                try await Task.sleep(for: .seconds(40))
                Issue.record("The replacement waited for the stopped driver")
                release()
            }
            defer { timeout.cancel() }
            await gate.wait()
            if failFirst { throw CocoaError(.featureUnsupported) }
        }
    }

    nonisolated func release() {
        gate.setFiresAtOnce(true)
        gate.releaseAll()
    }

    func disconnect() {
        stops.last?("device disconnected")
    }

    func emit(_ piece: AudioSamples, stale: Bool) {
        if stale {
            for callback in samples.dropLast() { callback(piece) }
            for callback in stops.dropLast() { callback("stale") }
        } else {
            samples.last?(piece)
        }
    }
}

private struct RestartRig: Sendable {
    let clock: TestClock
    let survey: FakeSurvey
    let source: RestartSource
    let watch = FakeOutputWatch()
    let epoch = OSAllocatedUnfairLock<Int?>(initialState: 0)
    let control = OSAllocatedUnfairLock(initialState: RecordingState(callMode: true))
    let input: SystemAudioInput
    let output = OSAllocatedUnfairLock(initialState: [Float]())
    let stops = OSAllocatedUnfairLock(initialState: 0)

    init(failFirst: Bool, grace: TestTimer? = nil, updateTimer: TestTimer? = nil) {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let survey = FakeSurvey(AudioSilence(bundleIDs: []))
        let source = RestartSource(failFirst: failFirst)
        self.clock = clock
        self.survey = survey
        self.source = source
        input = SystemAudioInput(
            silencedApps: { await survey.answer() },
            source: source,
            audioEpoch: { [epoch] in epoch.withLock { $0 } },
            savedControl: { [control] in control.withLock { $0 } },
            runningApps: { source.base.listed },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: SurveyDeadline(timeout: .seconds(3_600)),
            sourceDeadline: SurveyDeadline(timeout: .seconds(3_600)),
            filterDeadline: SurveyDeadline(timeout: .seconds(10)) { _ in
                if let updateTimer {
                    await updateTimer.wait()
                } else {
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            waitForBlockedUpdate: {
                if let grace {
                    await grace.wait()
                } else {
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            outputWatch: watch,
            ledger: AudioHoldLedger(now: { clock.instant }, write: { _ in }),
            logSurvey: { _ in },
            ownApp: nil,
            previews: PreviewAudioGate(clock: { clock.instant })
        )
    }

    var delivered: [Float] { output.withLock { $0 } }
    var stopCount: Int { stops.withLock { $0 } }

    func at(_ seconds: Double) {
        clock.set(clock.wall(at: seconds))
    }

    func start() async throws {
        survey.set(AudioSilence(bundleIDs: []))
        try await input.start(
            onSamples: { [output] piece in
                output.withLock { $0.append(contentsOf: piece.samples) }
            },
            onStop: { [stops] _ in stops.withLock { $0 += 1 } }
        )
    }

    func emit(_ value: Float, stale: Bool = false, heardAt: Date? = nil) async {
        let time = heardAt ?? clock.now
        let piece = AudioSamples(samples: [value], startedAt: time, heardAt: clock.heard(at: time))
        await source.emit(piece, stale: stale)
    }

    func stallAndStop() async throws -> Task<Void, Never> {
        try await start()
        survey.set(AudioSilence(bundleIDs: [firstApp.bundleID]))
        let old = Task { await input.refreshFilter() }
        try #require(await eventually(within: 30) { await source.active == 1 })
        await input.stop()
        return old
    }

    func requireMismatch() async {
        await emit(-1)
        #expect(input.heldSeconds > 0)
        survey.set(AudioSilence(bundleIDs: [firstApp.bundleID]))
        await input.refreshFilter()
        await emit(-2)
        #expect(input.heldSeconds == 0)
        #expect(delivered.isEmpty)
        #expect(await source.active == 1)
        #expect(await source.updates.count == 1)
    }

    func checkRecovery() async throws {
        try #require(
            await eventually(within: 30) {
                guard await source.updates.count == 2 else { return false }
                return input.lock.withLock { !input.surveying }
            }
        )
        let starts = await source.starts
        let first = try #require(starts.first)
        let last = try #require(starts.last)
        #expect(first != last)
        #expect(await source.updates == [first, last])
        #expect(
            await source.filters == [
                .leavingOut([firstApp.processID]), .leavingOut([secondApp.processID]),
            ]
        )
        #expect(await source.active == 0)
        #expect(await source.peak == 1)
        let previous = clock.now
        clock.set(previous.addingTimeInterval(3))
        await emit(-3, stale: true)
        await emit(-4, heardAt: previous)
        #expect(input.heldSeconds == 0)
        await emit(0.25)
        #expect(input.heldSeconds > 0)
        clock.set(previous.addingTimeInterval(4))
        await input.refreshFilter()
        await input.stop()
        #expect(delivered == [0.25])
        #expect(stopCount == 0)
        #expect(await source.updates.count == 2)
    }
}

@Suite(.timeLimit(.minutes(1))) struct SystemAudioUpdateRestartTests {
    @Test func anOldFilterChangeStillBlocksANewOneJustBeforeItsLimit() async throws {
        let rig = RestartRig(failFirst: false)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        try await rig.start()
        rig.at(44)
        rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        await rig.input.refreshFilter()
        #expect(await rig.source.updates.count == 1)
        #expect(rig.input.lock.withLock { rig.input.updateInFlight })
        await rig.input.stop()
        rig.source.release()
        await old.value
    }

    @Test func aNewStreamCanChangeItsFilterWhenAnOldChangeIsNeverAnswered() async throws {
        let rig = RestartRig(failFirst: false)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        try await rig.start()
        rig.at(46)
        rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        await rig.input.refreshFilter()
        #expect(await rig.source.updates.count == 2)
        #expect(await rig.source.filters.last == .leavingOut([secondApp.processID]))
        #expect(await rig.source.active == 1)
        #expect(rig.stopCount == 0)
        #expect(!rig.input.lock.withLock { rig.input.updateInFlight })

        rig.source.release()
        await old.value
        try #require(await eventually(within: 30) { await rig.source.active == 0 })
        #expect(await rig.source.updates.count == 2)
        rig.at(49)
        await rig.emit(-1, stale: true)
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25)
        #expect(rig.input.heldSeconds > 0)
        await rig.input.stop()
    }

    @Test(arguments: [false, true])
    func fourStartsShareOneCallAndOnlyTheLatestFilterResumes(fails: Bool) async throws {
        let rig = RestartRig(failFirst: fails)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        for index in 1...3 {
            rig.at(Double(index * 10))
            try await rig.start()
            await rig.emit(-1, stale: true)
            #expect(rig.input.heldSeconds == 0)
            await rig.requireMismatch()
            rig.survey.set(AudioSilence(bundleIDs: []))
            await rig.input.refreshFilter()
            await rig.emit(-5)
            #expect(rig.input.heldSeconds == 0)
            if index < 3 { await rig.input.stop() }
        }
        #expect(await rig.source.starts.count == 4)
        #expect(await rig.source.peak == 1)
        let listings = rig.source.base.listingCount
        rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        rig.source.release()
        await old.value
        try await rig.checkRecovery()
        #expect(rig.source.base.listingCount == listings + 2)
    }

    @Test func restoredFilterSettlesFromRecoveryEvenWhenTheInitialExclusionsReturn() async throws {
        let rig = RestartRig(failFirst: false)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        rig.at(10)
        try await rig.start()
        await rig.requireMismatch()
        rig.at(20)
        rig.survey.set(AudioSilence(bundleIDs: []))
        rig.source.release()
        await old.value
        try #require(
            await eventually(within: 30) {
                guard await rig.source.updates.count == 2 else { return false }
                return rig.input.lock.withLock { !rig.input.surveying }
            }
        )
        #expect(await rig.source.filters.last == .leavingOut([]))
        rig.at(23)
        await rig.emit(-1, heardAt: rig.clock.wall(at: 21.99))
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25, heardAt: rig.clock.wall(at: 22))
        #expect(rig.input.heldSeconds > 0)
        await rig.input.refreshFilter()
        await rig.input.stop()
        #expect(rig.delivered == [0.25])
    }

    @Test func inProgressSurveyCannotReplayTheBlockedFilter() async throws {
        let rig = RestartRig(failFirst: true)
        defer {
            rig.source.release()
            rig.survey.stopHanging()
        }
        let old = try await rig.stallAndStop()
        try await rig.start()
        await rig.requireMismatch()
        let listings = rig.source.base.listingCount
        rig.survey.hang()
        rig.survey.onNextAnswer {
            rig.survey.onNextAnswer {
                rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
            }
        }
        let busy = Task { await rig.input.refreshFilter() }
        try #require(await eventually(within: 30) { rig.source.base.listingCount > listings })
        rig.source.release()
        await old.value
        rig.survey.stopHanging()
        await busy.value
        try await rig.checkRecovery()
        #expect(rig.source.base.listingCount == listings + 3)
    }

    enum InspectionStage: CaseIterable, Sendable {
        case reset, outputSetup, listing
    }

    enum Revocation: CaseIterable, Sendable {
        case callMode, away, rapidUnlock
    }

    @Test(arguments: InspectionStage.allCases, Revocation.allCases)
    func revokedManualRestartSkipsFurtherInspection(stage: InspectionStage, reason: Revocation)
        async throws
    {
        let rig = RestartRig(failFirst: false)
        try await rig.start()
        let listings = rig.source.base.listingCount
        let away = OSAllocatedUnfairLock(initialState: false)
        let revoke: @Sendable () -> Void = {
            switch reason {
            case .callMode: rig.control.withLock { $0.callMode = false }
            case .away: away.withLock { $0 = true }
            case .rapidUnlock: rig.epoch.withLock { $0 = 1 }
            }
        }
        switch stage {
        case .reset: await rig.source.onNextStop(revoke)
        case .outputSetup: rig.watch.onNextStart(revoke)
        case .listing: await rig.source.onNextListing(revoke)
        }
        let inspections = OSAllocatedUnfairLock(initialState: 0)
        rig.survey.onNextAnswer { inspections.withLock { $0 += 1 } }
        await #expect(throws: CancellationError.self) {
            try await rig.input.start(
                generation: rig.input.bufferedGeneration,
                isAway: { away.withLock { $0 } },
                onSamples: { _ in Issue.record("Delivered revoked audio") },
                onStop: { _ in }
            )
        }
        #expect(rig.source.base.listingCount == listings + (stage == .listing ? 1 : 0))
        #expect(inspections.withLock { $0 } == 0)
        #expect(await rig.source.starts.count == 1)
        #expect(!rig.watch.isWatching)
        rig.control.withLock { $0.callMode = true }
        away.withLock { $0 = false }
        rig.input.applyManualMode(true)
        try await rig.start()
        #expect(inspections.withLock { $0 } == 1)
        #expect(await rig.source.starts.count == 2)
        await rig.input.stop()
    }

    @Test(arguments: [false, true])
    func deniedBeforeOrDuringRecoveryNeverUpdates(during: Bool) async throws {
        let rig = RestartRig(failFirst: false)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        try await rig.start()
        await rig.requireMismatch()
        let deny: @Sendable () -> Void = { rig.source.base.setPermission(.missing("synthetic")) }
        if during { rig.survey.onNextAnswer(deny) } else { deny() }
        let listings = rig.source.base.listingCount
        rig.source.release()
        await old.value
        try #require(await eventually(within: 30) { rig.stopCount == 1 })
        #expect(rig.source.base.listingCount == listings + (during ? 1 : 0))
        await rig.emit(-1)
        #expect(rig.input.heldSeconds == 0)
        #expect(await rig.source.updates.count == 1)
        #expect(rig.delivered.isEmpty)
        await rig.input.stop()
    }

    @Test(arguments: [false, true])
    func manualPermissionLostDuringSurveyOrLiveUpdateClosesDelivery(duringUpdate: Bool) async throws
    {
        let rig = RestartRig(failFirst: false)
        defer { rig.source.release() }
        try await rig.start()
        await rig.emit(-1)
        try #require(rig.input.heldSeconds > 0)
        rig.at(1)
        if duringUpdate {
            rig.survey.set(AudioSilence(bundleIDs: [firstApp.bundleID]))
            let refresh = Task { await rig.input.refreshFilter() }
            try #require(await eventually(within: 30) { await rig.source.active == 1 })
            rig.source.base.setPermission(.missing("synthetic"))
            rig.source.release()
            await refresh.value
        } else {
            rig.survey.onNextAnswer { rig.source.base.setPermission(.missing("synthetic")) }
            await rig.input.refreshFilter()
        }
        #expect(rig.stopCount == 1)
        #expect(rig.input.heldSeconds == 0)
        rig.at(5)
        await rig.emit(-2)
        #expect(rig.input.heldSeconds == 0)
        await rig.input.refreshFilter()
        #expect(rig.delivered.isEmpty)
        #expect(await rig.source.updates.count == (duringUpdate ? 1 : 0))
        await rig.input.stop()
    }

    @Test func grantLostInsideTheNewDriverCallKeepsSamplesClosed() async throws {
        let rig = RestartRig(failFirst: true)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        try await rig.start()
        await rig.requireMismatch()
        await rig.source.denyOnNextUpdate()
        rig.source.release()
        await old.value
        try #require(await eventually(within: 30) { rig.stopCount == 1 })
        rig.at(4)
        await rig.emit(-1)
        #expect(rig.input.heldSeconds == 0)
        #expect(await rig.source.updates.count == 2)
        #expect(await rig.source.peak == 1)
        #expect(rig.delivered.isEmpty)
        await rig.input.stop()
    }

    @Test(arguments: [false, true])
    func lossJustBeforeNativeStartRevokesOnlyThatMeeting(replace: Bool) async throws {
        let rig = RestartRig(failFirst: false)
        rig.input.meeting.useManual(false)
        try #require(rig.input.meeting.renew(meetingApp))
        let generation = rig.input.bufferedGeneration
        let source = rig.source.base
        rig.survey.onNextAnswer {
            source.onNextPermissionCheck {
                source.onNextPermissionCheck {
                    source.setPermission(.missing("synthetic"))
                    if replace { rig.input.meeting.renew(secondApp) }
                }
            }
        }
        do {
            try await rig.start()
            Issue.record("Permission was withdrawn before native capture began")
        } catch is CancellationError {}
        source.setPermission(.granted)
        #expect(await rig.source.starts.isEmpty)
        #expect(!rig.input.meeting.allows(generation))
        #expect(!rig.input.meeting.renew(meetingApp, continuing: true))
        #expect(rig.input.meeting.approvedApp == (replace ? secondApp : nil))
        try #require(rig.input.meeting.renew(secondApp, continuing: replace))
        try await rig.start()
        #expect(await rig.source.initial == [.only(secondApp)])
        await rig.input.stop()
    }

    @Test(arguments: [false, true], [false, true])
    func automaticReplacementKeepsItsOwnGrantOrRevokesImmediately(fails: Bool, revoke: Bool)
        async throws
    {
        let rig = RestartRig(failFirst: fails)
        defer { rig.source.release() }
        let old = try await rig.stallAndStop()
        try await rig.start()
        await rig.requireMismatch()
        await rig.input.stop()
        rig.input.meeting.useManual(false)
        rig.input.meeting.renew(meetingApp)
        try await rig.start()
        let generation = rig.input.bufferedGeneration
        #expect(await rig.source.initial.last == .only(meetingApp))
        await rig.emit(-1, stale: true)
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25)
        rig.at(0.5)
        await rig.input.refreshFilter()
        #expect(rig.delivered == [0.25])
        await rig.emit(0.5)
        #expect(rig.input.heldSeconds > 0)
        if revoke {
            rig.input.meeting.end()
            #expect(!rig.input.allowsBufferedAudio(generation: generation))
            await rig.input.refreshFilter()
            #expect(rig.input.heldSeconds == 0)
            #expect(rig.stopCount == 1)
            rig.input.meeting.renew(secondApp)
        }
        #expect(await rig.source.active == 1)
        let listings = rig.source.base.listingCount
        rig.source.release()
        await old.value
        await rig.emit(-2, stale: true)
        rig.at(1)
        await rig.input.refreshFilter()
        #expect(rig.source.base.listingCount == listings + (revoke ? 0 : 1))
        #expect(rig.input.meeting.approvedApp == (revoke ? secondApp : meetingApp))
        #expect(rig.input.allowsBufferedAudio(generation: generation) == !revoke)
        #expect(rig.stopCount == (revoke ? 1 : 0))
        #expect(rig.delivered == (revoke ? [0.25] : [0.25, 0.5]))
        #expect(await rig.source.updates.count == 1)
        #expect(await rig.source.peak == 1)
        await rig.input.stop()
    }
}

final class RetrySteps: Sendable {
    private let next = AsyncStream<Void>.makeStream()
    private let delays = OSAllocatedUnfairLock(initialState: [TimeInterval]())
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    var requested: [TimeInterval] { delays.withLock { $0 } }
    var wasCancelled: Bool { cancelled.withLock { $0 } }

    func wait(_ delay: TimeInterval) async {
        delays.withLock { $0.append(delay) }
        var iterator = next.stream.makeAsyncIterator()
        _ = await iterator.next()
        if Task.isCancelled { cancelled.withLock { $0 = true } }
    }

    func advance() {
        next.continuation.yield(())
    }

    func finish() {
        next.continuation.finish()
    }
}

private struct BlockedRecorder: Sendable {
    let rig: RestartRig
    let grace: TestTimer
    let updateTimer: TestTimer
    let retries: RetrySteps
    let mic: FakeAudioInput
    let away = OSAllocatedUnfairLock(initialState: false)
    let recorder: AudioRecorder
    let folder: URL

    init(failFirst: Bool = false) throws {
        let context = try makeTestContext()
        let grace = TestTimer()
        let updateTimer = TestTimer()
        let retries = RetrySteps()
        let mic = FakeAudioInput()
        let rig = RestartRig(failFirst: failFirst, grace: grace, updateTimer: updateTimer)
        self.grace = grace
        self.updateTimer = updateTimer
        self.retries = retries
        self.rig = rig
        self.mic = mic
        folder = context.dataDirectory
        recorder = AudioRecorder(
            context: context,
            chunkHandler: CollectingHandler(),
            inputs: [.mic: mic, .system: rig.input],
            options: AudioRecorderOptions(),
            timing: RetryTiming(wait: { await retries.wait($0) }),
            workFolder: context.dataDirectory.appendingPathComponent("work"),
            watchesSleep: false,
            reportsStreamCounts: true,
            isAway: { [away] in away.withLock { $0 } },
            now: { rig.clock.instant }
        )
    }

    func begin() async throws -> Task<Void, Never> {
        let old = try await rig.stallAndStop()
        rig.survey.set(AudioSilence(bundleIDs: []))
        await recorder.apply(RecordingState(callMode: true))
        try await recorder.start()
        try #require(await rig.source.starts.count == 2)
        await rig.requireMismatch()
        let status = await recorder.statusLine()
        #expect(status.contains("system saving nothing"))
        #expect(status.contains("filter update blocked"))
        return old
    }

    func stallCurrent() async throws -> Task<Void, Never> {
        await recorder.apply(RecordingState(callMode: true))
        try await recorder.start()
        await rig.emit(-1)
        try #require(rig.input.heldSeconds > 0)
        rig.at(1)
        rig.survey.set(AudioSilence(bundleIDs: [firstApp.bundleID]))
        let refresh = Task { await rig.input.refreshFilter() }
        try #require(await eventually(within: 30) { await rig.source.active == 1 })
        await rig.emit(-2)
        await rig.input.refreshFilter()
        #expect(await rig.source.starts.count == 1)
        #expect(retries.requested.isEmpty)
        return refresh
    }

    func expireUpdate() {
        updateTimer.setFiresAtOnce(true)
        updateTimer.releaseAll()
    }

    func expireGrace() {
        grace.setFiresAtOnce(true)
        grace.releaseAll()
    }

    func cleanUp() {
        rig.source.release()
        expireUpdate()
        expireGrace()
        retries.finish()
        try? FileManager.default.removeItem(at: folder)
    }

    func checkWaiting(_ delays: [TimeInterval]) async throws {
        try #require(await eventually(within: 30) { retries.requested == delays })
        let status = await recorder.statusLine()
        #expect(status.contains("waiting to retry (system audio filter update blocked)"))
        #expect(await rig.source.active == 1)
        #expect(await rig.source.updates.count == 1)
        #expect(mic.isRunning)
        #expect(mic.startCount == 1)
    }

    func waitForRecording() async throws {
        try #require(
            await eventually(within: 30) {
                await recorder.statusLine().contains("system recording")
            }
        )
    }

    func restart() async throws {
        retries.advance()
        try await waitForRecording()
    }

    func approve(_ app: ListedApp) async throws {
        try #require(recorder.updateMeetingAudio(bundleID: app.bundleID, pid: app.processID))
        try await waitForRecording()
    }
}

@Suite(.timeLimit(.minutes(1))) struct SystemAudioBlockedRestartTests {
    @Test(arguments: [false, true], [false, true])
    func savedPauseDiscardsTheOpenChunkBeforeRecorderApplication(pause: Bool, survey: Bool)
        async throws
    {
        let context = try makeTestContext()
        defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
        let rig = RestartRig(failFirst: false)
        let retries = RetrySteps()
        defer { retries.finish() }
        let handler = CollectingHandler()
        let recorder = AudioRecorder(
            context: context,
            chunkHandler: handler,
            inputs: [.system: rig.input],
            options: AudioRecorderOptions(streams: [.system], keepsSilence: true),
            timing: RetryTiming(wait: { await retries.wait($0) }),
            watchesSleep: false,
            now: { rig.clock.instant }
        )
        await recorder.apply(RecordingState(callMode: true))
        try await recorder.start()
        let generation = rig.input.bufferedGeneration
        let tail = TestAudio.tone(seconds: 2)
        let piece = AudioSamples(
            samples: tail,
            startedAt: rig.clock.now,
            heardAt: rig.clock.instant
        )
        await rig.source.emit(piece, stale: false)
        rig.at(3)
        await rig.input.refreshFilter()
        try #require(await eventually(within: 30) { await recorder.isHoldingAudio() })
        let saved = RecordingState(paused: pause, callMode: pause)
        rig.control.withLock { $0 = saved }
        if survey {
            await rig.input.refreshFilter()
            #expect(rig.input.allowsBufferedAudio(generation: generation) == !pause)
        } else {
            await rig.source.disconnect()
        }
        try #require(await eventually(within: 30) { !retries.requested.isEmpty })
        #expect(rig.input.allowsBufferedAudio(generation: generation) == !pause)
        #expect(await rig.source.starts.count == 1)
        let segments = try context.database.audioSegments.segments(
            from: .distantPast,
            to: .distantFuture
        )
        #expect(segments.map(\.stream) == (pause ? [] : [.system]))
        await recorder.apply(saved)
        await recorder.stop()
        await recorder.waitForChunkHandler()
        #expect(handler.chunks.map(\.samples) == (pause ? [] : [tail]))
    }

    @Test(arguments: [false, true])
    func currentUpdateTimesOutBeforeTheDriverReturns(fails: Bool) async throws {
        let test = try BlockedRecorder(failFirst: fails)
        defer { test.cleanUp() }
        let rig = test.rig
        let refresh = try await test.stallCurrent()
        test.expireUpdate()
        try await test.checkWaiting([1])
        await refresh.value
        test.updateTimer.setFiresAtOnce(false)
        #expect(rig.input.heldSeconds == 0)
        #expect(rig.source.base.listingCount == 2)
        test.mic.push([0.1], startingAt: rig.clock.now, heardAt: rig.clock.instant)
        rig.at(12)
        rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        try await test.restart()
        #expect(await rig.source.initial == [.leavingOut([]), .leavingOut([secondApp.processID])])
        await rig.emit(-3, stale: true)
        await rig.emit(-4, heardAt: rig.clock.wall(at: 1))
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25)
        rig.at(13)
        await rig.input.refreshFilter()
        try #require(
            await eventually(within: 30) {
                let details = await test.recorder.statusDetails()
                return ["mic", "system"].allSatisfy { stream in
                    details.contains { $0.hasPrefix("\(stream) totals: processed samples 1,") }
                }
            }
        )
        #expect(await rig.source.active == 1)
        await rig.requireMismatch()
        rig.survey.set(AudioSilence(bundleIDs: []))
        rig.source.release()
        try #require(
            await eventually(within: 30) {
                guard await rig.source.updates.count == 2 else { return false }
                return rig.input.lock.withLock { !rig.input.surveying }
            }
        )
        #expect(await rig.source.filters == [.leavingOut([firstApp.processID]), .leavingOut([])])
        #expect(await rig.source.peak == 1)
        #expect(test.mic.startCount == 1)
        #expect(test.retries.requested == [1])
        await test.recorder.stop()
    }

    @Test(arguments: [false, true], [false, true])
    func pauseOrEndCallCancelsPendingRecovery(pause: Bool, timedOut: Bool) async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let rig = test.rig
        let refresh = try await test.stallCurrent()
        if timedOut {
            test.expireUpdate()
            try await test.checkWaiting([1])
        }
        await test.recorder.apply(RecordingState(paused: pause, callMode: pause))
        try #require(
            await eventually(within: 30) {
                guard pause || !rig.input.meeting.isManual else { return false }
                return await test.recorder.statusLine().contains("system off")
            }
        )
        if timedOut {
            try #require(await eventually(within: 30) { test.retries.wasCancelled })
        }
        test.expireUpdate()
        await refresh.value
        rig.source.release()
        try #require(
            await eventually(within: 30) { rig.input.lock.withLock { !rig.input.updateInFlight } }
        )
        await rig.emit(-3)
        #expect(rig.input.heldSeconds == 0)
        #expect(await rig.source.starts.count == 1)
        #expect(test.retries.requested == (timedOut ? [1] : []))
        #expect(test.mic.isRunning == !pause)
        await test.recorder.stop()
    }

    @Test(arguments: [false, true])
    func interruptedMeetingCannotReuseConsentAfterManualTimeout(expired: Bool) async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let rig = test.rig
        let recorder = test.recorder
        let refresh = try await test.stallCurrent()
        test.expireUpdate()
        try await test.checkWaiting([1])
        await refresh.value
        await recorder.apply(RecordingState())
        try #require(await eventually(within: 30) { test.retries.wasCancelled })
        try await test.approve(meetingApp)
        let generation = rig.input.bufferedGeneration
        #expect(await rig.source.initial == [.leavingOut([]), .only(meetingApp)])
        await rig.emit(-1)
        try #require(rig.input.heldSeconds > 0)
        if expired {
            rig.at(4)
            await rig.input.refreshFilter()
        } else {
            await rig.source.disconnect()
        }
        try #require(
            await eventually(within: 30) { await recorder.statusLine().contains("system off") }
        )
        #expect(!rig.input.allowsBufferedAudio(generation: generation))
        #expect(rig.input.heldSeconds == 0)
        #expect(
            !recorder.updateMeetingAudio(
                bundleID: meetingApp.bundleID,
                pid: meetingApp.processID,
                continuing: true
            )
        )
        try await test.approve(secondApp)
        #expect(await rig.source.initial.last == .only(secondApp))
        #expect(await rig.source.active == 1)
        rig.source.release()
        try #require(
            await eventually(within: 30) { rig.input.lock.withLock { !rig.input.updateInFlight } }
        )
        await rig.emit(-2, stale: true)
        #expect(rig.input.heldSeconds == 0)
        #expect(rig.input.meeting.approvedApp == secondApp)
        await rig.emit(0.25)
        rig.at(expired ? 5 : 2)
        await rig.input.refreshFilter()
        try #require(
            await eventually(within: 30) {
                await recorder.statusDetails().contains {
                    $0.hasPrefix("system totals: processed samples 1,")
                }
            }
        )
        #expect(await rig.source.starts.count == 3)
        #expect(await rig.source.updates.count == 1)
        #expect(test.retries.requested == [1])
        #expect(test.mic.startCount == 1)
        await recorder.stop()
    }

    @Test func stalledOldDriverNeverReturnsBeforeFreshStreamDelivers() async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let old = try await test.begin()
        let rig = test.rig
        for _ in 0..<4 {
            rig.survey.set(AudioSilence(bundleIDs: []))
            await rig.input.refreshFilter()
            await rig.emit(-3)
            #expect(rig.input.heldSeconds == 0)
            #expect(await test.recorder.statusLine().contains("filter update blocked"))
        }
        #expect(test.retries.requested.isEmpty)
        #expect(await rig.source.starts.count == 2)
        test.expireGrace()
        try await test.checkWaiting([1])
        test.mic.push([0.1], startingAt: rig.clock.now, heardAt: rig.clock.instant)
        try #require(
            await eventually(within: 30) {
                await test.recorder.statusDetails().contains {
                    $0.hasPrefix("mic totals: processed samples 1,")
                }
            }
        )
        let listings = rig.source.base.listingCount
        rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        rig.at(5)
        try await test.restart()
        #expect(rig.source.base.listingCount == listings + 1)
        #expect(
            await rig.source.initial == [
                .leavingOut([]), .leavingOut([]), .leavingOut([secondApp.processID]),
            ]
        )
        rig.at(8)
        await rig.emit(-4, stale: true)
        await rig.emit(-5, heardAt: rig.clock.wall(at: 4))
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25)
        #expect(rig.input.heldSeconds > 0)
        rig.at(9)
        await rig.input.refreshFilter()
        try #require(
            await eventually(within: 30) {
                await test.recorder.statusDetails().contains {
                    $0.hasPrefix("system totals: processed samples 1,")
                }
            }
        )
        #expect(await rig.source.active == 1)
        #expect(await rig.source.peak == 1)
        #expect(test.mic.startCount == 1)
        await test.recorder.stop()
        rig.source.release()
        await old.value
    }

    @Test(arguments: [false, true])
    func lostPermissionDuringRestartSurveyKeepsTheNewStreamClosed(oldReturns: Bool) async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let old = try await test.begin()
        test.expireGrace()
        try await test.checkWaiting([1])
        let rig = test.rig
        if oldReturns {
            rig.source.release()
            await old.value
        }
        rig.survey.onNextAnswer { rig.source.base.setPermission(.missing("synthetic")) }
        test.retries.advance()
        try #require(await eventually(within: 30) { test.retries.requested == [1, 10] })
        test.retries.advance()
        try #require(await eventually(within: 30) { test.retries.requested == [1, 10, 30] })
        #expect(await test.recorder.statusLine().contains("system needs synthetic permission"))
        await rig.emit(-1)
        #expect(rig.input.heldSeconds == 0)
        #expect(await rig.source.starts.count == 2)
        #expect(await rig.source.active == (oldReturns ? 0 : 1))
        #expect(test.mic.isRunning)
        await test.recorder.stop()
        rig.source.release()
        await old.value
    }

    @Test(arguments: [false, true])
    func rapidUnlockDropsHeldAndDelayedPacketsBeforeAnotherSurvey(packetWhileLocked: Bool)
        async throws
    {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let rig = test.rig
        await test.recorder.apply(RecordingState(callMode: true))
        try await test.recorder.start()
        await rig.emit(-1)
        try #require(rig.input.heldSeconds > 0)
        test.away.withLock { $0 = true }
        rig.epoch.withLock { $0 = nil }
        rig.control.withLock { $0.callMode = false }
        rig.at(1)
        if packetWhileLocked {
            await rig.emit(-2)
            #expect(rig.input.heldSeconds == 0)
        }
        rig.at(2)
        rig.epoch.withLock { $0 = 1 }
        test.away.withLock { $0 = false }
        rig.at(2.1)
        await rig.emit(-3, heardAt: rig.clock.wall(at: 2.08))
        #expect(rig.input.heldSeconds == 0)
        await rig.input.refreshFilter()
        try #require(await eventually(within: 30) { test.retries.requested == [1] })
        let listings = rig.source.base.listingCount
        if !packetWhileLocked { rig.control.withLock { $0.callMode = true } }
        test.retries.advance()
        try #require(await eventually(within: 30) { test.retries.requested == [1, 10] })
        #expect(await rig.source.starts.count == 1)
        rig.control.withLock { $0.callMode = false }
        await test.recorder.apply(RecordingState(callMode: true))
        test.retries.advance()
        try #require(await eventually(within: 30) { test.retries.requested == [1, 10, 20] })
        #expect(await rig.source.starts.count == 1)
        #expect(rig.source.base.listingCount == listings)
        await test.recorder.apply(RecordingState())
        rig.control.withLock { $0.callMode = true }
        await test.recorder.apply(RecordingState(callMode: true))
        try await test.waitForRecording()
        #expect(await rig.source.starts.count == 2)
        rig.at(3)
        await rig.emit(-4, stale: true)
        #expect(rig.input.heldSeconds == 0)
        await rig.emit(0.25)
        try #require(rig.input.heldSeconds > 0)
        rig.at(4)
        await rig.input.refreshFilter()
        try #require(
            await eventually(within: 30) {
                await test.recorder.statusDetails().contains {
                    $0.hasPrefix("system totals: processed samples 1,")
                }
            }
        )
        await test.recorder.stop()
    }

    @Test func lockBlocksNativeStartBeforeTheRecorderUpdateArrives() async throws {
        let test = try BlockedRecorder()
        let rig = test.rig
        defer {
            rig.survey.stopHanging()
            test.cleanUp()
        }
        let refresh = try await test.stallCurrent()
        test.expireUpdate()
        try await test.checkWaiting([1])
        await refresh.value
        rig.source.release()
        rig.survey.hang()
        test.retries.advance()
        try #require(await eventually(within: 30) { rig.survey.isWaiting })
        test.away.withLock { $0 = true }
        rig.survey.stopHanging()
        try #require(await eventually(within: 30) { test.retries.requested == [1, 10] })
        #expect(await rig.source.starts.count == 1)
        #expect(!rig.watch.isWatching)
        var locked = RecordingState(callMode: true)
        locked.isAway = true
        await test.recorder.apply(locked)
        test.away.withLock { $0 = false }
        await test.recorder.apply(RecordingState(callMode: true))
        try await test.waitForRecording()
        #expect(await rig.source.starts.count == 2)
        await test.recorder.stop()
    }

    enum Interruption: CaseIterable, Sendable {
        case pause, stop, away, sleep
    }

    @Test(arguments: Interruption.allCases)
    func interruptionInvalidatesTheSuspendedManualRestartSurvey(_ interruption: Interruption)
        async throws
    {
        let test = try BlockedRecorder()
        let rig = test.rig
        defer {
            rig.survey.stopHanging()
            test.cleanUp()
        }
        let refresh = try await test.stallCurrent()
        test.expireUpdate()
        try await test.checkWaiting([1])
        await refresh.value
        rig.source.release()
        let generation = rig.input.bufferedGeneration
        rig.survey.hang()
        test.retries.advance()
        try #require(await eventually(within: 30) { rig.survey.isWaiting })
        let listings = rig.source.base.listingCount
        try #require(rig.watch.isWatching)
        switch interruption {
        case .pause:
            await test.recorder.apply(RecordingState(paused: true, callMode: true))
        case .stop:
            await test.recorder.stop()
        case .away:
            var away = RecordingState(callMode: true)
            away.isAway = true
            await test.recorder.apply(away)
        case .sleep:
            await test.recorder.setAsleep(true, start: 1)
        }
        #expect(!rig.input.meeting.allows(generation))
        #expect(!rig.input.allowsBufferedAudio(generation: generation))
        #expect(!rig.input.meeting.renew(meetingApp))
        #expect(await rig.source.starts.count == 1)
        #expect(!test.mic.isRunning)
        rig.survey.onNextAnswer {
            rig.survey.set(AudioSilence(bundleIDs: [secondApp.bundleID]))
        }
        rig.survey.stopHanging()
        try #require(await eventually(within: 30) { !rig.watch.isWatching })
        #expect(await rig.source.starts.count == 1)
        #expect(rig.source.base.listingCount == listings)
        switch interruption {
        case .stop: try await test.recorder.start()
        case .sleep: await test.recorder.setAsleep(false, start: 1)
        case .pause, .away: await test.recorder.apply(RecordingState(callMode: true))
        }
        try await test.waitForRecording()
        #expect(!rig.input.meeting.allows(generation))
        #expect(!rig.input.allowsBufferedAudio(generation: generation))
        #expect(rig.source.base.listingCount == listings + 1)
        #expect(await rig.source.initial == [.leavingOut([]), .leavingOut([secondApp.processID])])
        await test.recorder.stop()
    }

    @Test func repeatedChangesUseRecorderBackoffAndStopCancelsRetry() async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let old = try await test.begin()
        test.expireGrace()
        var delays: [TimeInterval] = []
        for delay: TimeInterval in [1, 10, 20, 40, 60, 60] {
            if !delays.isEmpty {
                test.rig.survey.set(AudioSilence(bundleIDs: []))
                try await test.restart()
                await test.rig.requireMismatch()
            }
            delays.append(delay)
            try await test.checkWaiting(delays)
            #expect(await test.rig.source.starts.count == delays.count + 1)
        }
        await test.recorder.stop()
        try #require(await eventually(within: 30) { test.retries.wasCancelled })
        test.rig.source.release()
        await old.value
        #expect(await test.rig.source.starts.count == 7)
        #expect(await test.rig.source.peak == 1)
        #expect(await test.recorder.statusLine().contains("system off"))
    }

    @Test(arguments: [false, true])
    func pauseOrDisconnectBeforeTimeoutCancelsTheRestart(disconnect: Bool) async throws {
        let test = try BlockedRecorder()
        defer { test.cleanUp() }
        let old = try await test.begin()
        let rig = test.rig
        let timeout = try #require(rig.input.lock.withLock { rig.input.blockedRestart })
        if disconnect {
            await rig.source.disconnect()
            try #require(await eventually(within: 30) { test.retries.requested == [1] })
            #expect(await test.recorder.statusLine().contains("device disconnected"))
        }
        await test.recorder.apply(RecordingState(paused: true, callMode: true))
        test.expireGrace()
        await timeout.value
        if disconnect {
            try #require(await eventually(within: 30) { test.retries.wasCancelled })
        }
        rig.source.release()
        await old.value
        await rig.emit(-1)
        #expect(rig.input.heldSeconds == 0)
        #expect(test.retries.requested == (disconnect ? [1] : []))
        #expect(await rig.source.starts.count == 2)
        #expect(await rig.source.updates.count == 1)
        #expect(await test.recorder.statusLine().contains("system off"))
        await test.recorder.stop()
    }
}
