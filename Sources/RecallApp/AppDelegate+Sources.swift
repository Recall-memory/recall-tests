import Foundation
import RecallAudio
import RecallCore
import RecallKit
import RecallScreen
import RecallServer
import RecallStorage

extension AppDelegate {
    func makeSources(context: CaptureContext) throws -> LiveSources {
        let verification =
            VerificationLaunch.marked ? VerificationLaunch.current?.browserVerification() : nil
        let frames = context.visualRecord.enabled ? RecentFrames(verification: verification) : nil
        let coverage = context.visualRecord.enabled ? CaptureCoverage() : nil
        LocalPlayLive.shared.use(coverage)
        let pipeline = try CapturePipeline.live(
            config: context.config,
            exclusions: context.exclusions,
            store: context.database.moments,
            frames: frames,
            shortestUpdateGap: 30
        )
        let gate = awayGate
        let early = gate.early
        let exclusions = context.exclusions
        let isAway: @Sendable () -> Bool = {
            gate.isAway || early?.isClosed == true || exclusions.isChanging
        }
        let pause = SavedPause(control: controller.control)
        let isPaused: @Sendable () -> Bool = { pause.isPaused }
        let isHeld: @Sendable () -> Bool = { pause.isPaused || exclusions.isChanging }
        let screenText = ScreenTextSource(
            pipeline: pipeline,
            interval: context.config.captureInterval,
            isAway: isAway,
            isPaused: isHeld,
            changes: pause.changes,
            secondsSinceInput: { ScreenTextSource.secondsSinceLastInput() },
            onReport: { [weak self, quietWatch] report in
                quietWatch.reported(report)
                Task { @MainActor in self?.handle(report) }
            }
        )
        let standard = LiveSources.standard(
            context: context,
            screenText: screenText,
            isAway: { isAway() || pause.isPaused },
            audioAway: { gate.audioCheck() || pause.isPaused },
            refusesSound: { early?.refuses($0) == true },
            audioEpoch: { gate.audioEpoch },
            savedControl: { [control = controller.control] in
                control.currentOrPaused()
            },
            isPaused: isPaused,
            isMicrophoneOff: { pause.isMicrophoneOff },
            frames: frames,
            liveCoverage: coverage
        )
        quietWatch.follow(
            standard.compactMap { $0 as? FrameRecorder }.first,
            captureInterval: context.config.captureInterval
        )
        let recorders = standard.map { source -> any StatusSource in
            if let audio = source as? AudioRecorder {
                statusItem.audio = audio
                audio.onLostSound { [weak self] range in
                    Task { @MainActor in self?.meetings.audioLost(range) }
                }
                audio.onMicrophoneGap { [weak self] range in
                    Task { @MainActor in self?.meetings.microphoneMissed(range) }
                }
            }
            guard let recorder = source as? any CaptureSource else { return source }
            return AwayAwareSource(wrapping: recorder, gate: gate)
        }
        let ownWindows = OwnWindowRecorder(
            context: context,
            isAway: { gate.isAway || early?.isAsleep == true },
            isPaused: isHeld,
            changes: pause.changes
        )
        ownWindowScene.attach(to: searchPanel)
        ownWindowScene.recorder = ownWindows
        let meaning = MeaningSetup(tier: context.tier)
        let engine = meaning.engine()
        let search = ServiceSearch(
            database: context.database,
            engine: engine,
            isReady: { meaning.folder.isDownloaded(meaning.model) },
            unavailableReason: { meaning.unavailableReason }
        )
        let media = MediaFolder(dataDirectory: context.dataDirectory)
        panelSearch = PanelSearch(
            context: context,
            search: search,
            offloaded: OffloadedMedia(mediaFolder: media) { [weak self] file in
                guard let self else { throw CocoaError(.fileReadNoSuchFile) }
                try await fetchFromGoogleDrive(file, media: media)
            }
        )
        let unwrapped: [any StatusSource] = [
            LocalServer(context: context, control: controller.control, searcher: search),
            AwayStoppingSource(
                wrapping: EmbeddingIndexer(
                    database: context.database,
                    engine: engine,
                    unavailableReason: meaning.unavailableReason
                ),
                gate: gate
            ),
        ]
        let own: [any StatusSource] = [AwayAwareSource(wrapping: ownWindows, gate: gate)]
        let live = LiveSources(sources: own + recorders + unwrapped) { [weak self] request in
            Task { @MainActor in self?.buffersDiscarded(at: request) }
        }
        pause.onPause { [weak live] state in Task { await live?.pauseSeen(state) } }
        return live
    }

    private func buffersDiscarded(at request: Date?) {
        interruptMeetings(forget: true)
        contextRange.cancel()
        if let request {
            logger.log("delete request: dropped buffered audio, video and screen text state")
            statusWriter.buffersDiscardedAt = request
        } else {
            logger.warning("delete request: a stopping source could not confirm its discard")
        }
        searchPanel.dismiss()
        controller.update { $0.lastScreenText = nil }
        refreshSourceLines()
    }
}
