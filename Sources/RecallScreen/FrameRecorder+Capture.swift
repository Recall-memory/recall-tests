import Foundation
import RecallCore

extension FrameRecorder {
    func followState() async {
        let previous = lastChange
        let change = Task {
            await previous?.value
            await self.startOrStopCapture()
        }
        lastChange = change
        await change.value
    }

    var wantsCapture: Bool {
        started && context.visualRecord.enabled && state.recordsScreenPixels
    }

    private func startOrStopCapture() async {
        defer { watchVideoSpace() }
        if wantsCapture, capturing,
            state.visualTrial != trialInEffect || context.exclusions.version != listInEffect
        {
            await stopCapture(keepOpenSegments: true)
        }
        let wanted = wantsCapture && (capturing ? videoGap.hold == nil : canStartVideo())
        if wanted && !capturing {
            await startCapture()
        } else if !wanted && capturing {
            await stopCapture(keepOpenSegments: !state.paused)
        } else if state.paused {
            recentFrames?.forgetAll()
            discardOpenSegments()
        }
        if !wanted {
            restartTask?.cancel()
            restartTask = nil
            problem = nil
        }
    }

    private func startCapture() async {
        restartTask?.cancel()
        restartTask = nil
        let trial = state.visualTrial
        let discards = bufferDiscards
        let exclusions = context.exclusions
        let (list, version) = exclusions.versioned
        let rate =
            trial.steadySampling
            ? FrameKeeper.steadyFramesPerSecond : context.visualRecord.maxFramesPerSecond
        keeper.reset(steady: trial.steadySampling)
        keeper.maxFramesPerSecond = rate
        captureCount += 1
        let current = captureCount
        let inbox = FrameInbox(
            capacity: FrameInbox.capacity(
                maxFramesPerSecond: rate,
                displays: FrameInbox.activeDisplays(),
                longestHold: HeldFrames.longestHold(for: trial)
            ),
            ledger: ledger
        )
        var settings = FrameSourceSettings(
            resolutionScale: context.visualRecord.resolutionScale,
            maxFramesPerSecond: rate,
            exclusions: list,
            ledger: ledger,
            trial: trial
        )
        let frontWindow = self.frontWindow
        let recorderIsAway = self.isAway
        let isAway: @Sendable () -> Bool = {
            recorderIsAway() || exclusions.version != version
        }
        settings.arrival = ArrivalBlock(isBlocked: isAway)
        missed = trial.steadySampling ? nil : MissedPictures()
        settings.missed = missed
        ledger.watching()
        do {
            try await source.start(
                settings: settings,
                onFrame: { frame in
                    inbox.put(
                        frontWindow.checked(
                            frame,
                            unreadAddress: trial.unreadAddress,
                            capturedWhileAway: isAway()
                        )
                    )
                },
                onStop: { [weak self] reason in
                    Task { await self?.sourceStopped(reason, capture: current) }
                }
            )
        } catch {
            inbox.finish()
            scheduleRestart(because: "\(error)")
            return
        }
        if videoGap.hold != nil {
            guard wantsCapture, state.visualTrial == trial, bufferDiscards == discards,
                canStartVideo()
            else {
                inbox.finish()
                await source.stop()
                return
            }
            videoGap.recovered(at: now())
        }
        problem = nil
        capturing = true
        capturingSince = restartTiming.clock()
        trialInEffect = trial
        listInEffect = version
        session = trial == .off ? nil : CaptureSessionID()
        rules =
            trial == .off
            ? nil : RecordedRules(list, checks: BrowserDetection.checks(context.config))
        self.inbox = inbox
        consumer = Task {
            for await frame in inbox.frames {
                await self.handle(frame)
            }
        }
    }

    func stopCapture(keepOpenSegments: Bool, unanswered: Bool = false) async {
        let stoppedAt = now()
        if let capturingSince,
            restartTiming.ranHealthy(since: capturingSince, unanswered: unanswered)
        {
            failuresInARow = 0
        }
        capturingSince = nil
        capturing = false
        for renewal in renewals.values { renewal.cancel() }
        renewals = [:]
        privacySkip.allowed()
        await source.stop()
        inbox?.finish()
        inbox = nil
        await consumer?.value
        consumer = nil
        refusedPictures = [:]
        recentFrames?.forgetAll()
        if keepOpenSegments && !state.paused {
            await saveOpenSegments(endingAt: stoppedAt)
        } else {
            discardOpenSegments()
        }
    }

    private func sourceStopped(_ reason: String, capture: Int) async {
        let previous = lastChange
        let change = Task {
            await previous?.value
            await self.stopAndScheduleRestart(reason, capture: capture)
        }
        lastChange = change
        await change.value
    }

    private func stopAndScheduleRestart(_ reason: String, capture: Int) async {
        guard capture == captureCount, capturing else { return }
        problem = "stopped (\(reason))"
        let sustained = capturingSince.map { restartTiming.clock() - $0 >= .seconds(3) } ?? false
        let unanswered = reason == FrameSourceError.notAnswering.description
        await stopCapture(keepOpenSegments: true, unanswered: unanswered)
        scheduleRestart(because: reason, sustained: sustained && !unanswered)
    }

    private func scheduleRestart(because reason: String, sustained: Bool = false) {
        let delay: TimeInterval
        if reason == ScreenCaptureFrameSource.displaysChanged {
            delay = restartTiming.first
        } else {
            failuresInARow += 1
            let backoff = restartTiming.delay(afterFailures: failuresInARow)
            delay = sustained ? min(backoff, 15) : backoff
        }
        problem = "stopped (\(reason)), trying again in \(Int(delay.rounded(.up))) s"
        restartTask?.cancel()
        let wait = restartTiming.wait
        restartTask = Task { [weak self] in
            try? await wait(delay)
            guard !Task.isCancelled else { return }
            await self?.followState()
        }
    }
}

struct RestartTiming: Sendable {
    var first: TimeInterval = 2
    var longest: TimeInterval = 60
    var wait: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    var healthyRun: TimeInterval = 10
    var healthyRunBeforeNoAnswer: TimeInterval = 60
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }

    func delay(afterFailures failures: Int) -> TimeInterval {
        let doublings = Double(max(0, min(failures - 1, 10)))
        return min(longest, first * pow(2, doublings))
    }

    func ranHealthy(since start: ContinuousClock.Instant, unanswered: Bool = false) -> Bool {
        clock() - start >= .seconds(unanswered ? healthyRunBeforeNoAnswer : healthyRun)
    }
}

struct CheckedFrame: Sendable {
    var frame: ScreenFrame
    var blockedBy: ExclusionReason?
    var blockedApp: String?
    var capturedWhileAway = false
}
