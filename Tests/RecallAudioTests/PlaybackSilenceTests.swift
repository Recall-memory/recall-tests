import Foundation
import RecallCore
import Testing

@testable import RecallAudio

private let call = ListedApp(processID: 10, bundleID: "com.example.call")
private let callLevel: Float = 0.2
private let chromeLevel: Float = 0.3
private let chromeApp: Int32 = 30
private let piece = AudioChunk.transcriptionSampleRate / 10

private let chrome = PlaybackSilence(
    processID: 30,
    bundleID: "com.google.Chrome",
    name: "Google Chrome",
    situation: "has a window that could not be read",
    fallback: "a Google Chrome window that could not be read"
)

private func helper(on: Bool, watched: Bool = true) -> AudioProcess {
    AudioProcess(
        objectID: 7,
        processID: 31,
        parentProcessID: 30,
        bundleID: "com.google.Chrome.helper",
        isRunningOutput: on,
        watched: watched
    )
}

private func callObject(on: Bool) -> AudioProcess {
    AudioProcess(objectID: 8, processID: 10, bundleID: "com.example.call", isRunningOutput: on)
}

private func guarded(_ apps: [PlaybackSilence] = [chrome]) -> AudioSilence {
    AudioSilence(bundleIDs: ["com.example.player"], whilePlaying: apps)
}

private func callPieces(in chunks: [AudioChunk]) -> Int {
    chunks.reduce(0) { total, chunk in
        total + chunk.samples.filter { abs($0 - callLevel) < 0.0001 }.count
    } / piece
}

private func louderPieces(in chunks: [AudioChunk]) -> Int {
    chunks.reduce(0) { total, chunk in
        total + chunk.samples.filter { $0 > callLevel + 0.0001 }.count
    } / piece
}

private func startedRig(
    silence: AudioSilence = guarded(),
    watch: FakeOutputWatch? = FakeOutputWatch([helper(on: false)]),
    alsoRunning: [ListedApp] = []
) async throws -> SystemAudioRig {
    let rig = try SystemAudioRig(
        silence: silence,
        outputWatch: watch,
        alsoRunning: alsoRunning
    )
    rig.source.setApps([call])
    try await rig.recorder.start()
    await rig.recorder.apply(RecordingState(callMode: true))
    return rig
}

@Test func aQuietBrowserInDoubtLetsOtherAppsBeRecorded() async throws {
    let rig = try await startedRig()

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(
        rig.input.statusNote()
            == "Google Chrome has a window that could not be read; "
            + "system audio is silenced while Google Chrome plays"
    )
    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 30)
}

@Test func playbackFromABrowserInDoubtDropsAudioFromTheLastReadThatSawItQuiet() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 2)
    rig.clock.set(rig.at(3.1))
    watch.set([helper(on: true)])
    rig.source.play([call.processID: callLevel], seconds: 1.9, from: rig.at(3.1))
    await rig.survey(at: 5)

    #expect(rig.input.statusNote()?.hasPrefix("silenced: Google Chrome is playing") == true)
    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 20)
}

@Test func audioIsDroppedUntilASurveyHasSeenTheBrowserQuiet() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(silence: AudioSilence(bundleIDs: []), watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 5.5, from: rig.at(0))
    await rig.survey(at: 2.5)
    rig.clock.set(rig.at(3))
    watch.set([helper(on: true)])
    rig.clock.set(rig.at(5))
    watch.set([helper(on: false)])
    rig.survey.set(guarded())
    await rig.survey(at: 5.5)

    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 25)
}

@Test func consecutiveSilentSurveysChargeTheCurrentReasonWithoutRefiltering() async throws {
    let clock = LedgerClock()
    let ledger = AudioHoldLedger(now: { clock.now }, write: { _ in })
    let watch = FakeOutputWatch([helper(on: true)])
    let rig = try SystemAudioRig(silence: guarded(), outputWatch: watch, ledger: ledger)
    try await rig.recorder.start()
    await rig.recorder.apply(RecordingState(callMode: true))

    rig.source.play([call.processID: callLevel], seconds: 1, from: rig.at(0))
    clock.advance(.seconds(1))
    rig.survey.set(AudioSilence(bundleIDs: [], everything: true))
    await rig.survey(at: 1)
    rig.source.play([call.processID: callLevel], seconds: 2, from: rig.at(1))
    clock.advance(.seconds(2))
    #expect(ledger.silencedSeconds == [.surveyLoud: 1, .silenced: 2])

    watch.set([], notify: false)
    rig.survey.set(guarded())
    await rig.survey(at: 3)
    #expect(rig.input.statusNote()?.contains("has not been seen") == true)
    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(3))
    clock.advance(.seconds(3))
    #expect(ledger.silencedSeconds == [.surveyLoud: 1, .silenced: 5])
    #expect(abs((ledger.snapshot.drops[.surveyLoud] ?? 0) - 1) < 0.001)
    #expect(abs((ledger.snapshot.drops[.silenced] ?? 0) - 5) < 0.001)
    #expect(ledger.snapshot.released == 0)
    #expect(rig.source.filters == [.hearingNothing])

    rig.survey.set(AudioSilence(bundleIDs: []))
    await rig.survey(at: 6)
    rig.source.play([call.processID: callLevel], seconds: 2, from: rig.at(7))
    clock.advance(.seconds(3))
    await rig.survey(at: 9)
    #expect(ledger.silencedSeconds == [.surveyLoud: 1, .silenced: 5])
    #expect(rig.source.filters == [.hearingNothing, .leavingOut([])])
    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 20)
}

@Test func aPlaybackSurveyCanReplaceAnAllAppHoldWithoutRefiltering() async throws {
    let rig = try await startedRig(
        silence: AudioSilence(bundleIDs: [], everything: true),
        watch: FakeOutputWatch([helper(on: true)])
    )
    rig.survey.set(guarded())
    await rig.survey(at: 1)
    rig.source.play([call.processID: callLevel], seconds: 1, from: rig.at(1))
    #expect(rig.input.ledger.snapshot.drops.keys.sorted() == [.surveyLoud])
    #expect(rig.source.filters == [.hearingNothing])
    #expect(await rig.finish().isEmpty)
}

@Test func aBrowserThatCannotBeMappedSilencesEverythingAsBefore() async throws {
    let rig = try await startedRig(watch: FakeOutputWatch([helper(on: false)], canWatch: false))

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(
        rig.input.statusNote()
            == "silenced: Google Chrome has a window that could not be read, and sound processes cannot be read"
    )
    #expect(rig.source.filters.last == .hearingNothing)
    #expect(await rig.finish().isEmpty)
}

@Test func withNoOutputWatchABrowserInDoubtSilencesEverything() async throws {
    let rig = try await startedRig(watch: nil)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(rig.source.filters.last == .hearingNothing)
    #expect(await rig.finish().isEmpty)
}

@Test func aHelperWhoseListenerFailedSilencesEverything() async throws {
    let rig = try await startedRig(watch: FakeOutputWatch([helper(on: false, watched: false)]))

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(
        rig.input.statusNote()
            == "silenced: Google Chrome has a window that could not be read, and its sound process cannot be watched"
    )
    #expect(await rig.finish().isEmpty)
}

@Test func aProcessListThatCannotBeReadSilencesEverything() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    watch.setReadable(false)
    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(rig.source.filters.last == .hearingNothing)
    #expect(await rig.finish().isEmpty)
}

@Test func playbackTheListenerMissedDropsEverythingHeld() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    rig.clock.set(rig.at(2))
    watch.set([helper(on: true)], notify: false)
    await rig.survey(at: 3)

    #expect(await rig.finish().isEmpty)
}

@Test func anExcludedAppWithNoWindowSilencesOnlyWhileItPlays() async throws {
    let vault = AudioProcess(objectID: 9, processID: 50, bundleID: "com.example.vault")
    let watch = FakeOutputWatch([vault])
    let rig = try await startedRig(
        silence: AudioSilence(bundleIDs: ["com.example.vault"]),
        watch: watch,
        alsoRunning: [ListedApp(processID: 50, bundleID: "com.example.vault")]
    )

    rig.source.play([call.processID: callLevel], seconds: 2, from: rig.at(0))
    await rig.survey(at: 2)
    #expect(
        rig.input.statusNote()
            == "com.example.vault is excluded and has no window; "
            + "system audio is silenced while com.example.vault plays"
    )
    rig.source.play([call.processID: callLevel], seconds: 1, from: rig.at(2))
    rig.clock.set(rig.at(3))
    var playing = vault
    playing.isRunningOutput = true
    watch.set([playing])
    rig.source.play([call.processID: callLevel], seconds: 1, from: rig.at(3))
    await rig.survey(at: 4)

    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 20)
    #expect(louderPieces(in: chunks) == 0)
}

@Test func theHistoryKeepsAnIntervalWhenItsObjectIsReusedByAnotherProcess() {
    let start = ContinuousClock.now
    var history = OutputHistory(watching: true)
    history.record([helper(on: false)], startedAt: start, finishedAt: start, event: nil)
    history.record(
        [helper(on: true)],
        startedAt: start + .seconds(0.5),
        finishedAt: start + .seconds(0.6),
        event: .output(objectID: 7)
    )
    let reused = AudioProcess(objectID: 7, processID: 99, bundleID: "com.example.other")
    history.record(
        [reused],
        startedAt: start + .seconds(1),
        finishedAt: start + .seconds(1),
        event: nil
    )

    #expect(
        history.ranges(for: chrome).map { [$0.from, $0.until] }
            == [
                [start + .seconds(-0.25), nil],
                [start + .seconds(0.25), nil],
            ]
    )
    history.settle(
        surveyStartedAt: start + .seconds(2),
        finishedAt: start + .seconds(2.1)
    )
    #expect(
        history.ranges(for: chrome).map { [$0.from, $0.until] }
            == [
                [start + .seconds(-0.25), start + .seconds(2.1)],
                [start + .seconds(0.25), start + .seconds(2.1)],
            ]
    )
    #expect(!history.isLoud(chrome))
    history.forget(settledBefore: start + .seconds(3))
    #expect(history.ranges(for: chrome).isEmpty)
}

@Test func aSurveyThatStartedBeforeTheFlagWentOffDoesNotSettleIt() {
    let start = ContinuousClock.now
    var history = OutputHistory(watching: true)
    history.record([helper(on: false)], startedAt: start, finishedAt: start, event: nil)
    history.record(
        [helper(on: true)],
        startedAt: start + .seconds(1),
        finishedAt: start + .seconds(1),
        event: .output(objectID: 7)
    )
    history.record(
        [helper(on: false)],
        startedAt: start + .seconds(2),
        finishedAt: start + .seconds(2),
        event: .output(objectID: 7)
    )

    history.settle(
        surveyStartedAt: start + .seconds(1.5),
        finishedAt: start + .seconds(2.5)
    )

    #expect(history.isLoud(chrome))
}

@Test func aPlaybackSilenceOwnsItsAppItsChildrenAndItsHelperBundles() {
    #expect(chrome.owns(AudioProcess(objectID: 1, processID: 30)))
    #expect(chrome.owns(AudioProcess(objectID: 2, processID: 31, parentProcessID: 30)))
    #expect(
        chrome.owns(AudioProcess(objectID: 3, processID: 32, bundleID: "com.google.chrome.helper"))
    )
    #expect(
        !chrome.owns(AudioProcess(objectID: 4, processID: 33, bundleID: "com.google.chromecast"))
    )
    #expect(!chrome.owns(AudioProcess(objectID: 5, processID: 34, parentProcessID: 1)))
    #expect(
        chrome.identifies(
            AudioProcess(objectID: 6, processID: 35, parentProcessID: 31, ancestorProcessIDs: [30])
        )
    )
    #expect(
        !chrome.identifies(
            AudioProcess(objectID: 3, processID: 32, bundleID: "com.google.chrome.helper")
        )
    )
}

@Test func onlyChromiumBrowsersCanBeMapped() {
    #expect(PlaybackMapping.isMappable(browserBundleID: "com.google.Chrome"))
    #expect(PlaybackMapping.isMappable(browserBundleID: "com.brave.Browser"))
    #expect(!PlaybackMapping.isMappable(browserBundleID: "com.apple.Safari"))
    #expect(!PlaybackMapping.isMappable(browserBundleID: "org.mozilla.firefox"))
    #expect(!PlaybackMapping.isMappable(browserBundleID: "com.example.unknown"))
}

@Test func aListenerEventThatArrivesLateDropsFromTheLastReadThatSawItQuiet() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)
    rig.source.play([call.processID: callLevel], seconds: 0.1, from: rig.at(3))
    rig.clock.set(rig.at(3.1))
    watch.set([helper(on: true)], notify: false)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.5,
        from: rig.at(3.1)
    )
    rig.clock.set(rig.at(3.6))
    watch.fire(.output(objectID: 7))
    rig.clock.set(rig.at(4))
    watch.set([helper(on: false)])
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 30)
}

@Test func aFlagThatWentOnAndOffBeforeItsEventWasReadDropsEverythingHeld() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3.1, from: rig.at(0))
    await rig.survey(at: 3)
    rig.clock.set(rig.at(3.1))
    watch.set([helper(on: true)], notify: false)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.3,
        from: rig.at(3.1)
    )
    rig.clock.set(rig.at(3.4))
    watch.set([helper(on: false)], notify: false)
    rig.source.play([call.processID: callLevel], seconds: 0.1, from: rig.at(3.4))
    rig.clock.set(rig.at(3.5))
    watch.fire(.output(objectID: 7))
    rig.source.play([call.processID: callLevel], seconds: 1.5, from: rig.at(3.5))
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 30)
}

@Test func aPulseReportedAfterAnotherReadStillDropsEverythingHeld() async throws {
    let watch = FakeOutputWatch([helper(on: false), callObject(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 2.5, from: rig.at(0))
    await rig.survey(at: 2)
    rig.clock.set(rig.at(2.5))
    watch.set([helper(on: true), callObject(on: false)], notify: false)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.3,
        from: rig.at(2.5)
    )
    rig.clock.set(rig.at(2.8))
    watch.set([helper(on: false), callObject(on: false)], notify: false)
    rig.source.play([call.processID: callLevel], seconds: 0.7, from: rig.at(2.8))
    rig.clock.set(rig.at(3))
    watch.set([helper(on: false), callObject(on: true)])
    rig.clock.set(rig.at(3.5))
    watch.fire(.output(objectID: 7))
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 20)
}

@Test func aListChangeDropsEverythingHeldWhileABrowserIsInDoubt() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.5,
        from: rig.at(3)
    )
    rig.clock.set(rig.at(3.5))
    watch.fire(.list)
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 30)
}

@Test func anEventWhoseReadFailsDropsEverythingHeld() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 2, from: rig.at(0))
    await rig.survey(at: 2)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 1,
        from: rig.at(2)
    )
    rig.clock.set(rig.at(3))
    watch.setReadable(false)
    watch.fire(.output(objectID: 7))
    watch.setReadable(true)
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 20)
}

@Test func aPrivateWindowClosedWhileItsAudioIsHeldReleasesNoneOfIt() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try await startedRig(watch: watch)

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)
    rig.clock.set(rig.at(3.1))
    watch.set([helper(on: true)], notify: false)
    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.9,
        from: rig.at(3.1)
    )
    rig.survey.set(AudioSilence(bundleIDs: ["com.example.player"]))
    await rig.survey(at: 4)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
    #expect(callPieces(in: chunks) == 30)
}

@Test func aHelperOfAListedAppWithNoWindowDoesNotSilenceOtherApps() async throws {
    let helper = ListedApp(processID: 50, bundleID: "com.apple.Passwords.MenuBarExtra")
    let list = ExclusionList.defaults
    #expect(
        list.exclusionReason(bundleID: helper.bundleID, windowTitle: "", url: nil)
            == .blockedApp(bundleID: helper.bundleID)
    )
    let rig = try await startedRig(
        silence: AudioSilence(bundleIDs: list.bundleIDs),
        watch: FakeOutputWatch([]),
        alsoRunning: [helper]
    )

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(rig.input.statusNote() == nil)
    #expect(rig.source.filters.last != .hearingNothing)
    #expect(callPieces(in: await rig.finish()) == 30)
}

@Test func anExcludedAppWhoseAudioProcessIsNotItsOwnSilencesEverything() async throws {
    let shared = AudioProcess(
        objectID: 11,
        processID: 70,
        parentProcessID: 1,
        bundleID: "com.apple.WebKit.GPU"
    )
    let sameName = AudioProcess(
        objectID: 12,
        processID: 71,
        parentProcessID: 1,
        bundleID: "com.example.vault.helper"
    )
    let rig = try await startedRig(
        silence: AudioSilence(bundleIDs: ["com.example.vault"]),
        watch: FakeOutputWatch([shared, sameName]),
        alsoRunning: [ListedApp(processID: 50, bundleID: "com.example.vault")]
    )

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(
        rig.input.statusNote()
            == "silenced: com.example.vault is excluded and has no window, and its sound process has not been seen"
    )
    #expect(rig.source.filters.last == .hearingNothing)
    #expect(await rig.finish().isEmpty)
}

@Test func aBrowserWhoseAudioProcessWasNeverSeenSilencesEverything() async throws {
    let rig = try await startedRig(watch: FakeOutputWatch([]))

    rig.source.play([call.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    #expect(
        rig.input.statusNote()
            == "silenced: Google Chrome has a window that could not be read, and its sound process has not been seen"
    )
    #expect(rig.source.filters.last == .hearingNothing)
    #expect(await rig.finish().isEmpty)
}

@Test func anEventBeforeTheFilterExistsIsKept() async throws {
    let watch = FakeOutputWatch([helper(on: false)])
    let rig = try SystemAudioRig(silence: guarded(), outputWatch: watch)
    rig.source.setApps([call])
    rig.survey.onNextAnswer {
        watch.set([helper(on: true)])
        watch.set([helper(on: false)])
    }
    try await rig.recorder.start()
    await rig.recorder.apply(RecordingState(callMode: true))

    rig.source.play(
        [call.processID: callLevel, chromeApp: chromeLevel],
        seconds: 0.2,
        from: rig.at(0)
    )
    rig.source.play([call.processID: callLevel], seconds: 2.8, from: rig.at(0.2))
    await rig.survey(at: 3)

    let chunks = await rig.finish()
    #expect(louderPieces(in: chunks) == 0)
}

private func churn(
    _ rig: SystemAudioRig,
    watch: FakeOutputWatch,
    base: [AudioProcess],
    newcomer: AudioProcess,
    seconds: Int
) async {
    for tenth in 0..<(seconds * 10) {
        let time = Double(tenth) / 10
        rig.clock.set(rig.at(time))
        if tenth % 10 == 5 {
            watch.set(tenth % 20 == 5 ? base + [newcomer] : base)
        }
        rig.source.play([call.processID: callLevel], seconds: 0.1, from: rig.at(time))
        if tenth % 20 == 19 {
            await rig.survey(at: time + 0.1)
        }
    }
}

@Test func otherAppsAudioProcessesComingAndGoingDoNotDropAudioWhileABrowserIsQuiet() async throws {
    let player = AudioProcess(
        objectID: 20,
        processID: 50,
        parentProcessID: 1,
        isRunningOutput: true
    )
    let base = [helper(on: false), player]
    let watch = FakeOutputWatch(base)
    let rig = try await startedRig(watch: watch)

    let newcomer = AudioProcess(objectID: 21, processID: 60, parentProcessID: 1)
    await churn(rig, watch: watch, base: base, newcomer: newcomer, seconds: 20)

    #expect(rig.input.statusNote()?.hasPrefix("Google Chrome has a window") == true)
    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) == 200)
}

@Test func aBrowserHelperThatAppearsBetweenReadsDropsSinceTheLastRead() async throws {
    let base = [helper(on: false)]
    let watch = FakeOutputWatch(base)
    let rig = try await startedRig(watch: watch)

    let newcomer = AudioProcess(
        objectID: 22,
        processID: 32,
        parentProcessID: 30,
        bundleID: "com.google.Chrome.helper"
    )
    await churn(rig, watch: watch, base: base, newcomer: newcomer, seconds: 4)

    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) < 20)
}

@Test func anAudioProcessWhoseOwnerCannotBeReadDropsSinceTheLastRead() async throws {
    let base = [helper(on: false)]
    let watch = FakeOutputWatch(base)
    let rig = try await startedRig(watch: watch)

    let newcomer = AudioProcess(objectID: 23, processID: 0)
    await churn(rig, watch: watch, base: base, newcomer: newcomer, seconds: 4)

    let chunks = await rig.finish()
    #expect(callPieces(in: chunks) < 20)
}

@Test func statusReportsTheRemainingPrivacyHoldWhenTheBrowserClears() async throws {
    let rig = try await startedRig()
    let prefix = "Recent window privacy check."
    #expect(!rig.input.statusDetails().contains { $0.hasPrefix(prefix) })
    rig.survey.set(AudioSilence(bundleIDs: []))
    await rig.survey(at: 4)
    #expect(rig.input.statusDetails().contains { $0.hasPrefix(prefix) })
    await rig.survey(at: 16)
    #expect(!rig.input.statusDetails().contains { $0.hasPrefix(prefix) })
    _ = await rig.finish()
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RECALL_PLAYBACK_TRANSITION_CONTROL"] == "1"),
    arguments: [2.5, 6.0, 15.0, 26.0]
)
func formerGuardPlaybackTransitionControl(delay: Double) async throws {
    let clock = TestClock(Date(timeIntervalSince1970: 0))
    let source = FakeSystemAudioSource(
        apps: [ListedApp(processID: chromeApp, bundleID: chrome.bundleID)],
        heard: { clock.heard(at: $0) }
    )
    let watch = FakeOutputWatch([helper(on: true)])
    let survey = FakeSurvey(guarded())
    let ledger = AudioHoldLedger(now: { clock.instant }, write: { _ in })
    let timer = TestTimer()
    defer {
        timer.setFiresAtOnce(true)
        timer.releaseAll()
    }
    let input = SystemAudioInput(
        silencedApps: { await survey.answer() },
        source: source,
        runningApps: { source.listed },
        now: { clock.instant },
        refreshInterval: nil,
        deadline: SurveyDeadline(sleep: { _ in await timer.wait() }),
        outputWatch: watch,
        ledger: ledger,
        logSurvey: { _ in }
    )
    let (counts, output) = AsyncStream.makeStream(of: Int.self)
    try await input.start(
        onSamples: { piece in
            let allowedOnly = piece.samples.allSatisfy { $0 == callLevel }
            #expect(allowedOnly)
            output.yield(piece.samples.count)
        },
        onStop: { _ in Issue.record("Unexpected stop") }
    )
    let rate = AudioChunk.transcriptionSampleRate
    #expect(source.filters == [.hearingNothing])
    source.push(Array(repeating: chromeLevel, count: rate), startingAt: clock.now)
    let returned = 1.0
    clock.set(clock.wall(at: returned))
    watch.set([helper(on: false)])
    survey.set(AudioSilence(bundleIDs: []))
    for offset in stride(from: 0.5, to: delay, by: 2.0) {
        clock.set(clock.wall(at: returned + offset))
        await input.refreshFilter()
    }
    #expect(source.filters.last == .leavingOut([]))
    #expect(ledger.snapshot.released == 0)
    let start = returned + delay
    clock.set(clock.wall(at: start))
    watch.set([helper(on: true)])
    let burst = 32 * piece
    for index in 0..<32 {
        clock.set(clock.wall(at: start + Double(index) / 10))
        if index == 16 { await input.refreshFilter() }
        source.push(Array(repeating: callLevel, count: piece), startingAt: clock.now)
    }
    clock.set(clock.wall(at: start + 3.2))
    watch.set([helper(on: false)])
    clock.set(clock.wall(at: start + 3.5))
    await input.refreshFilter()
    let tally = ledger.snapshot
    let held = input.heldSeconds
    await input.stop()
    output.finish()
    var delivered = 0
    for await count in counts { delivered += count }
    let guardedSamples = delay == 2.5 || delay == 6 ? burst : 0
    let expected = burst - guardedSamples
    #expect(held == 0)
    #expect(delivered == expected)
    #expect(abs(tally.received * Double(rate) - Double(rate + burst)) < 0.01)
    #expect(abs(tally.released * Double(rate) - Double(expected)) < 0.01)
    #expect(abs((tally.drops[.surveyLoud] ?? 0) - 1) < 0.000001)
    let guardedSeconds = tally.drops[.guardPlaying] ?? 0
    #expect(abs(guardedSeconds * Double(rate) - Double(guardedSamples)) < 0.01)
    #expect(abs(tally.dropped - 1 - guardedSeconds) < 0.000001)
}
