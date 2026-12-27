import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallAudio

@MainActor
private final class WallClock {
    var date: Date

    init(_ date: Date) {
        self.date = date
    }
}

@MainActor
private func recentPlayer(
    _ sounds: SilentSounds,
    _ script: TickScript,
    _ clock: WallClock,
    seconds: TimeInterval = 30
) -> TimelinePlayerModel {
    let model = TimelinePlayerModel(
        makeSound: sounds.make,
        gate: PreviewAudioGate(),
        tick: script.tick,
        now: { clock.date }
    )
    script.model = model
    model.configureRecent(seconds: seconds)
    return model
}

@MainActor
private final class ReplayProbe {
    weak var player: TimelinePlayerModel?
    var count = 0
    var heard: Bool?
    var clips = 0
    var capture: RecentCapture? = .recording
    var asked: [ClosedRange<Date>] = []
    var allowed = true
}

private func second(_ marker: Int16) -> [Int16] {
    [Int16](repeating: marker, count: TimelineFixture.rate)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayOpensLiveAndMutedOnTheRealWindowWithGapsKept() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(2, updated: 6, app: "Notes")
    let tape = try fixture.recording(18, seconds: 8)
    _ = try fixture.speech(20, length: 3, segment: tape)
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let sounds = SilentSounds()
    let model = recentPlayer(sounds, TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)

    #expect(model.canShow)
    #expect(model.isLive)
    #expect(model.sound == .muted)
    #expect(!model.playing)
    #expect(model.window == RecentReplayWindow(start: fixture.start, end: clock.date))
    #expect(model.evidence?.selection.stretches.count == 1)
    #expect(model.evidence?.selection.length == 30)
    #expect(model.offset == 30)
    #expect(model.clock == clock.date)
    #expect(model.evidence?.lines.count == 2)
    #expect(model.hasRecentContent)
    #expect(sounds.events.isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplaySpanSnapsToTheVisibleChoices() {
    let model = TimelinePlayerModel()
    model.configureRecent(seconds: 200)
    #expect(model.recent?.seconds == 300)
    model.configureRecent(seconds: 5_000)
    #expect(model.recent?.seconds == 3_600)
    model.configureRecent(seconds: 1)
    #expect(model.recent?.seconds == 30)
    #expect(RecentReplay.spans.map(RecentReplay.label) == ["30s", "5m", "1h"])
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayPlayFromLiveRewindsToTheFirstContentAndReturnsToLive() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let script = TickScript(step: 0.5)
    let model = recentPlayer(SilentSounds(), script, clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.togglePlayback()
    #expect(model.playing)
    #expect(!model.isLive)
    #expect(model.offset == 5)
    await model.finished()

    #expect(!model.playing)
    #expect(model.isLive)
    #expect(model.offset == 30)
    #expect(script.times.first == fixture.start.addingTimeInterval(5))
    #expect(script.times.count > 40)
    let increasing = zip(script.times, script.times.dropFirst()).allSatisfy { $0 < $1 }
    #expect(increasing)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayConsentFromLivePlaysTheLatestSpeechAndAScrubHearsMidClip() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let tape = try fixture.recording(8, seconds: 8)
    _ = try fixture.speech(10, length: 4, segment: tape)
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let sounds = SilentSounds()
    let script = TickScript(step: 0.5)
    let model = recentPlayer(sounds, script, clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    script.onTick = { if $0 == 2 { model.pause() } }
    model.consentToSound()
    #expect(model.sound == .on)
    #expect(model.playing)
    #expect(model.offset == 10)
    await model.finished()

    #expect(sounds.events.first == .play(0, 0))
    #expect(sounds.clips == [second(3_000) + second(4_000) + second(5_000) + second(6_000)])

    script.onTick = { if $0 == 3 { model.pause() } }
    model.seek(to: 12)
    model.play()
    await model.finished()

    #expect(sounds.events.contains(.play(1, 2)))
    #expect(sounds.sounding.isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayKeepsAClipPlayingAcrossAChunkBoundary() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let after = fixture.start.addingTimeInterval(40).timeIntervalSince1970
    let boundary = Date(
        timeIntervalSince1970: (after / RecentReplay.chunk).rounded(.up) * RecentReplay.chunk
    )
    let edge = boundary.timeIntervalSince(fixture.start)
    let tape = try fixture.recording(edge - 4, seconds: 12)
    _ = try fixture.speech(edge - 2, length: 4, segment: tape)
    _ = try fixture.speech(edge + 5, length: 2, segment: tape)
    let clock = WallClock(boundary.addingTimeInterval(20))
    let sounds = SilentSounds()
    let script = TickScript(step: 0.25)
    let model = recentPlayer(sounds, script, clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    #expect(model.evidence?.lines.count == 2)
    model.seek(to: 8)
    script.onTick = { _ in
        if let time = model.place?.time, time > boundary.addingTimeInterval(8) { model.pause() }
    }
    model.consentToSound()
    #expect(model.playing)
    await model.finished()

    #expect(script.times.contains { $0 < boundary })
    #expect(script.times.contains { $0 > boundary })
    #expect(sounds.clips.count == 2)
    #expect(sounds.clips.first == second(3_000) + second(4_000) + second(5_000) + second(6_000))
    #expect(sounds.clips.last == second(10_000) + second(11_000))
    #expect(sounds.events.first == .play(0, 0))
    #expect(sounds.events.contains(.play(1, 0)))
    #expect(sounds.events.firstIndex(of: .stop(0)) ?? 0 > 0)
    #expect(sounds.sounding.isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayShowsNothingInARealGapInsteadOfTheLastImage() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(0, updated: 5, app: "Notes")
    try fixture.frameRows([1, 4])
    _ = try fixture.moment(20, updated: 28, app: "Mail")
    let clock = WallClock(fixture.start.addingTimeInterval(100))
    let model = recentPlayer(SilentSounds(), TickScript(), clock, seconds: 300)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    let window = try #require(model.window)
    #expect(model.evidence?.selection.length == 300)

    model.seek(to: fixture.start.addingTimeInterval(4.5).timeIntervalSince(window.start))
    #expect(model.frame?.record.capturedAt == fixture.start.addingTimeInterval(4))

    model.seek(to: fixture.start.addingTimeInterval(12).timeIntervalSince(window.start))
    #expect(model.frame == nil)
    #expect(model.image == nil)
    #expect(model.frameStage == .missing)
    #expect(!model.canCheckAgain)
    #expect(model.clock == fixture.start.addingTimeInterval(12))
    #expect(model.behind(at: clock.date) == 88)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayLiveShowsTheNewestFrameOnlyWhileItIsRecent() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(0, updated: 5, app: "Notes")
    try fixture.frameRows([1, 4])
    let clock = WallClock(fixture.start.addingTimeInterval(20))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    #expect(model.isLive)
    #expect(model.frame?.record.capturedAt == fixture.start.addingTimeInterval(4))

    clock.date = fixture.start.addingTimeInterval(29)
    model.configureRecent(seconds: 300)
    await model.load(items: [], context: fixture.context)
    #expect(model.frame != nil)

    clock.date = fixture.start.addingTimeInterval(120)
    await model.refreshRecent()
    #expect(model.isLive)
    #expect(model.frame == nil)
    #expect(model.frameStage == .checking || model.frameStage == .missing)
    #expect(model.lastFrameAt == fixture.start.addingTimeInterval(4))
    model.capture = { .recording }
    #expect(model.frameStage == .missing)
    model.capture = { .paused }
    #expect(model.frameStage == .paused)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayKeepsAScrubbedPositionWhileDataRefreshesAndGoLiveFollowsNow() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.seek(to: 10)
    #expect(!model.isLive)

    _ = try fixture.moment(25, updated: 33, app: "Mail")
    clock.date = fixture.start.addingTimeInterval(36)
    await model.refreshRecent()
    let frozen = RecentReplayWindow(
        start: fixture.start,
        end: fixture.start.addingTimeInterval(30)
    )
    #expect(model.window == frozen)
    #expect(model.clock == fixture.start.addingTimeInterval(10))
    #expect(model.evidence?.lines.count == 2)
    #expect(model.behind(at: clock.date) == 26)

    model.goLive()
    await model.finished()
    #expect(model.isLive)
    #expect(model.window?.end == clock.date)
    #expect(model.clock == clock.date)
    #expect(model.behind(at: clock.date) == nil)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayAsksToSaveTheWindowOnceThenOnlyWhatIsNew() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }
    let probe = ReplayProbe()
    model.requestSave = { probe.asked.append($0) }

    await model.load(items: [], context: fixture.context)
    #expect(probe.asked == [fixture.start...fixture.start.addingTimeInterval(30)])

    clock.date = fixture.start.addingTimeInterval(32)
    await model.refreshRecent()
    #expect(probe.asked.last == fixture.start.addingTimeInterval(30)...clock.date)

    model.chooseSpan(300)
    await model.finished()
    #expect(model.recent?.seconds == 300)
    #expect(model.evidence?.selection.length == 300)
    #expect(probe.asked.last == clock.date.addingTimeInterval(-300)...fixture.start)
    #expect(probe.asked.count == 3)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayPausesWhenARefreshEmptiesTheWindowDuringPlayback() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let probe = ReplayProbe()
    let model = TimelinePlayerModel(
        makeSound: SilentSounds().make,
        tick: {
            await Task.yield()
            probe.count += 1
            if probe.count == 2 {
                _ = try fixture.context.database.moments.delete(
                    from: fixture.start,
                    to: fixture.start.addingTimeInterval(30)
                )
                await probe.player?.refreshRecent()
            }
            return 0.25
        },
        now: { clock.date }
    )
    probe.player = model
    model.configureRecent(seconds: 30)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.play()
    #expect(model.playing)
    await model.finished()

    #expect(probe.count == 2)
    #expect(!model.playing)
    #expect(!model.hasRecentContent)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayWithNothingSavedStaysLiveAndUsable() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    #expect(model.canShow)
    #expect(!model.hasRecentContent)
    #expect(model.notice == nil)
    #expect(model.frameStage == .checking)
    let probe = ReplayProbe()
    model.capture = { probe.capture }
    #expect(model.frameStage == .saving)
    probe.capture = .paused
    #expect(model.frameStage == .paused)
    probe.capture = .screenOff
    #expect(model.frameStage == .screenOff)
    probe.capture = nil
    #expect(model.frameStage == .checking)
    model.togglePlayback()
    model.step(by: -1)
    #expect(!model.playing)
    #expect(model.isLive)
    #expect(model.clock == clock.date)
    #expect(model.recent?.wider == 300)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayStopsWhenAccessIsLost() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    let probe = ReplayProbe()
    await model.load(items: [], context: fixture.context, canAccess: { probe.allowed })
    #expect(model.canShow)

    probe.allowed = false
    await model.refreshRecent()
    #expect(model.evidence == nil)
    #expect(model.window == nil)
    #expect(!model.canShow)
    #expect(model.recent?.live == true)
}

@Test func recentReplayTailMergeKeepsSettledItemsAndDropsReplacedOnes() throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let early = try fixture.moment(0, updated: 4, app: "Old")
    let settled = try fixture.moment(10, updated: 20, app: "Settled")
    let open = try fixture.moment(25, updated: 40, app: "Open")
    let grown = try fixture.moment(26, updated: 50, app: "Grown")
    let from = fixture.start.addingTimeInterval(30)
    let merged = RecentReplay.merged(
        [early, settled, open],
        tail: [grown],
        from: from,
        start: fixture.start.addingTimeInterval(5)
    )
    #expect(merged.map(\.source) == [settled.source, grown.source])
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayDropsDecodedSoundForARowDeletedWhilePlaying() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let tape = try fixture.recording(8, seconds: 8)
    _ = try fixture.speech(10, length: 4, segment: tape)
    _ = try fixture.moment(0, updated: 29, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let sounds = SilentSounds()
    let probe = ReplayProbe()
    let model = TimelinePlayerModel(
        makeSound: sounds.make,
        gate: PreviewAudioGate(),
        tick: {
            await Task.yield()
            probe.count += 1
            if probe.count == 2 {
                _ = try fixture.context.database.transcripts.delete(
                    from: fixture.start,
                    to: fixture.start.addingTimeInterval(30)
                )
                await probe.player?.refreshRecent()
            }
            if probe.count == 3 {
                probe.heard = !sounds.sounding.isEmpty
                probe.player?.pause()
            }
            return 0.25
        },
        now: { clock.date }
    )
    probe.player = model
    model.configureRecent(seconds: 30)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.seek(to: 10)
    model.consentToSound()
    await model.finished()

    #expect(sounds.events.first == .play(0, 0))
    #expect(probe.heard == false)
    #expect(model.evidence?.lines.count == 1)
    #expect(model.staleSince == nil)
    #expect(!model.hasSpeech)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayIgnoresAnOlderRefreshThatFinishesLast() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    clock.date = fixture.start.addingTimeInterval(32)
    let older = Task { await model.refreshRecent() }
    await Task.yield()
    clock.date = fixture.start.addingTimeInterval(34)
    await model.refreshRecent()
    await older.value

    #expect(model.window?.end == fixture.start.addingTimeInterval(34))
    #expect(model.clock == fixture.start.addingTimeInterval(34))
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayLabelsAHeldLiveFrameWithItsRealAge() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(0, updated: 18, app: "Notes")
    try await fixture.movie(4, first: 0xFFFF_0000, second: 0xFF00_00FF)
    let clock = WallClock(fixture.start.addingTimeInterval(20))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    await model.settled()
    #expect(model.isLive)
    #expect(model.image != nil)
    #expect(model.frame?.record.capturedAt == fixture.start.addingTimeInterval(4.75))
    #expect(model.frameAge(at: clock.date) == 15.25)
    #expect(model.lastFrameAt == fixture.start.addingTimeInterval(4.75))

    model.seek(to: 10)
    #expect(model.frameAge(at: clock.date) == nil)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayPlaysTheCurrentVersionOfSpeechRelabelledBeforePlay() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let tape = try fixture.recording(8, seconds: 8)
    let spoken = try fixture.speech(10, length: 4, segment: tape)
    _ = try fixture.moment(0, updated: 29, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let sounds = SilentSounds()
    let probe = ReplayProbe()
    let model = TimelinePlayerModel(
        makeSound: sounds.make,
        gate: PreviewAudioGate(),
        tick: {
            await Task.yield()
            probe.count += 1
            if probe.count == 1 {
                await probe.player?.refreshRecent()
                probe.clips = sounds.clips.count
            }
            if probe.count == 3 { probe.player?.pause() }
            return 0.25
        },
        now: { clock.date }
    )
    probe.player = model
    model.configureRecent(seconds: 30)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.seek(to: 10)
    guard case .audio(var record) = spoken.source else {
        Issue.record("expected speech")
        return
    }
    record.speaker = "Speaker 2"
    #expect(try fixture.context.database.transcripts.updateSpeakers(of: [record]) == 1)

    model.consentToSound()
    await model.finished()

    #expect(probe.clips == 0)
    #expect(sounds.clips.count == 1)
    #expect(sounds.events.first == .play(0, 0.25))
    #expect(model.evidence?.lines.contains { $0.title.hasPrefix("Speaker 2") } == true)
    #expect(model.silent.isEmpty)
    #expect(sounds.sounding.isEmpty)
}

@Test func recentReplayTailMergePrefersTheTailCopyOfAnOldSource() throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let stale = try fixture.moment(0, updated: 10, app: "Notes")
    guard case .screen(var moment) = stale.source else {
        Issue.record("expected screen")
        return
    }
    moment.updatedAt = fixture.start.addingTimeInterval(200)
    let grown = SearchItem(source: .screen(moment), snippet: "", score: 1, foundBy: [.keyword])
    let merged = RecentReplay.merged(
        [stale],
        tail: [grown],
        from: fixture.start.addingTimeInterval(150),
        start: fixture.start
    )
    #expect(merged.map(\.source) == [grown.source])
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayStaysLiveOnEndOrAStepPastNow() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(5, updated: 9, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }

    await model.load(items: [], context: fixture.context)
    model.key(124)
    #expect(model.isLive)
    model.key(119)
    #expect(model.isLive)
    model.key(123)
    #expect(!model.isLive)
    #expect(model.offset == 29)
    #expect(model.recent?.refresh == .seconds(15))
    model.key(119)
    await model.finished()
    #expect(model.isLive)
    #expect(model.recent?.refresh == .seconds(1))
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayInvalidatesTheWarningWhenItsLastSpeechAgesOut() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let tape = try fixture.recording(4, seconds: 4)
    _ = try fixture.speech(4, length: 4, segment: tape)
    _ = try fixture.moment(24, updated: 28)
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let sounds = SilentSounds()
    let player = recentPlayer(sounds, TickScript(), clock)
    defer { player.stop() }
    await player.load(items: [], context: fixture.context)
    player.askForSound()
    let first = try #require(player.pendingSound)
    clock.date = fixture.start.addingTimeInterval(32)
    await player.refreshRecent()
    #expect(player.pendingSound?.id == first.id)
    clock.date = fixture.start.addingTimeInterval(50)
    await player.refreshRecent()
    try #require(!player.hasSpeech && player.hasRecentContent)
    #expect(player.sound == .muted && player.pendingSound == nil && player.soundPlan == nil)
    player.answerSound(first, .play)
    #expect(player.isLive && !player.playing && player.sound == .muted)
    let next = try fixture.recording(45, seconds: 4)
    _ = try fixture.speech(45, length: 4, segment: next)
    await player.refreshRecent()
    try #require(player.hasSpeech)
    player.askForSound()
    let second = try #require(player.pendingSound)
    player.answerSound(first, .play)
    #expect(player.pendingSound?.id == second.id && first.id != second.id)
    #expect(player.isLive && !player.playing && sounds.events.isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayBackActivatesAfterSpeechExpiresAndReleasesSpaceOnBlur() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let tape = try fixture.recording(4, seconds: 4)
    _ = try fixture.speech(4, length: 4, segment: tape)
    _ = try fixture.moment(24, updated: 28)

    for key: UInt16 in [36, 49, 76] {
        let controller = SearchPanelController()
        let panel = try #require(
            controller.prepare(search: fixture.panel.search, state: audioState(nil))
        )
        let clock = WallClock(fixture.start.addingTimeInterval(30))
        let sounds = SilentSounds()
        let player = recentPlayer(sounds, TickScript(), clock)
        defer { player.stop() }
        let session = try #require(panel.showRecent(player: player))
        await player.load(items: [], context: fixture.context)
        #expect(controller.handle(46))
        try #require(player.pendingSound != nil)
        clock.date = fixture.start.addingTimeInterval(50)
        await player.refreshRecent()
        try #require(!player.hasSpeech && player.hasRecentContent && player.sound == .muted)

        player.backControlFocused = true
        #expect(SearchWindow.blocksRepeat(key, additional: controller.suppressRepeat))
        #expect(!controller.handle(key, .shift))
        #expect(panel.timeline === session && !player.playing)
        if key == 49 {
            player.backControlFocused = false
            #expect(controller.handle(49))
            #expect(panel.timeline === session && player.playing && player.sound == .muted)
            player.pause()
            player.backControlFocused = true
        }
        #expect(controller.handle(key))
        #expect(panel.timeline == nil && !player.playing && !player.backControlFocused)
        #expect(sounds.events.isEmpty)
    }
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
func settingsSuspendReplayUntilTheSameSessionReturns(coverBeforeLoad: Bool) async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let panel = SearchPanelModel()
    panel.update(audioState(nil), search: fixture.panel.search)
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let player = recentPlayer(SilentSounds(), TickScript(), clock)
    let session = try #require(panel.showRecent(player: player))
    defer { panel.closeTimeline() }
    let probe = ReplayProbe()
    player.requestSave = { probe.asked.append($0) }
    let page = SettingsModel(
        dataDirectory: fixture.context.dataDirectory,
        usage: { nil },
        handle: { _ in Issue.record("Unexpected settings action") }
    )
    if coverBeforeLoad { panel.showSettings(page, starting: false) }
    await player.load(items: [], context: fixture.context, canAccess: panel.gate(session) { true })
    let initial = probe.asked
    #expect(initial.count == (coverBeforeLoad ? 0 : 1))
    let original = player.window
    panel.showSettings(page, starting: false)
    #expect(panel.visibleTimeline == nil && panel.timeline === session)
    #expect(panel.showRecent() == nil)
    clock.date = fixture.start.addingTimeInterval(150)
    await player.refreshRecent()
    #expect(probe.asked == initial && player.window == original)
    panel.returnToSearch()
    for _ in 0..<500 where probe.asked == initial {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(panel.visibleTimeline === session && !player.loading && !player.playing)
    #expect(player.window?.end == clock.date)
    #expect(probe.asked == initial + [clock.date.addingTimeInterval(-30)...clock.date])
    panel.showSettings(page, starting: false)
    panel.closeTimeline()
    panel.returnToSearch()
    clock.date = fixture.start.addingTimeInterval(180)
    await player.refreshRecent()
    #expect(panel.visibleTimeline == nil && probe.asked.count == initial.count + 1)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func recentReplayExpectsSpeechOnlyWhileSoundMayBeRecorded() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    _ = try fixture.moment(20, updated: 28, app: "Notes")
    let clock = WallClock(fixture.start.addingTimeInterval(30))
    let model = recentPlayer(SilentSounds(), TickScript(), clock)
    defer { model.stop() }
    await model.load(items: [], context: fixture.context)
    try #require(model.isLive && model.hasRecentContent)

    model.capture = { .recording }
    #expect(model.awaitingSpeech(at: clock.date))
    model.audio = { AudioCapture(recording: [.mic], unknown: []) }
    #expect(model.awaitingSpeech(at: clock.date))
    model.capture = { .paused }
    #expect(!model.awaitingSpeech(at: clock.date))
    model.capture = { .screenOff }
    #expect(model.awaitingSpeech(at: clock.date))
    model.audio = { AudioCapture(recording: [], unknown: []) }
    #expect(!model.awaitingSpeech(at: clock.date))
}
