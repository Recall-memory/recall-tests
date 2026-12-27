import Foundation
import RecallAudio
import RecallCore
import os

package final class CommandSwitches: Sendable {
    package enum Stop: Equatable, Sendable { case paused, locked, displayAsleep, microphoneOff }

    package static let checkEvery: Duration = .milliseconds(250)

    private struct Seen {
        var stamp: FileStamp?
        var state = RecordingState.unreadable
        var hadFile = false
        var lostFile = false
        var appRan = false
        var pause = false
        var lock = false
    }

    private let control: RecordingControl
    private let unsavedPause: UnsavedPauseSignal
    private let gate = AwayGate()
    private let session: @Sendable () -> SessionProbe
    private let display: @Sendable () -> SessionProbe
    private let date: @Sendable () -> Date
    private let seen = OSAllocatedUnfairLock(initialState: Seen())

    package init(
        control: RecordingControl,
        session: @escaping @Sendable () -> SessionProbe = { .currentSession() },
        display: @escaping @Sendable () -> SessionProbe = { .current() },
        date: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.control = control
        self.session = session
        self.display = display
        self.date = date
        unsavedPause = UnsavedPauseSignal(dataDirectory: control.dataDirectory)
    }

    private var appHasRun: Bool {
        let file = AppStatusFile.url(in: control.dataDirectory)
        do {
            _ = try FileManager.default.attributesOfItem(atPath: file.path)
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    private var isUntouched: Bool {
        let hasRun = appHasRun
        return seen.withLock {
            if hasRun { $0.appRan = true }
            return !$0.appRan && !$0.lostFile
        }
    }

    private func onFile() -> RecordingState {
        let stamp = control.fileStamp()
        if let stamp, let kept = seen.withLock({ $0.stamp == stamp ? $0.state : nil }) {
            return kept
        }
        let state = control.currentOrPaused()
        let isSettled = control.fileStamp() == stamp
        seen.withLock {
            $0.stamp = isSettled ? stamp : nil
            $0.state = state
            if stamp == .missing {
                $0.lostFile = $0.hadFile
            } else {
                $0.hadFile = true
                $0.lostFile = false
            }
        }
        return state
    }

    private func choices() -> RecordingState {
        var state = onFile()
        if state.isIncomplete, isUntouched {
            if state.pauseIsUnknown { state.paused = false }
            if state.microphoneIsUnknown { state.microphoneEnabled = true }
        }
        if state.timedPauseIsOver(at: date()) { state.paused = false }
        if unsavedPause.isOn { state.paused = true }
        if state.paused { seen.withLock { $0.pause = true } }
        return state
    }

    private var isLocked: Bool {
        let probe = session()
        gate.set(.screenLocked, active: probe.showsLocked)
        gate.set(.otherUser, active: probe.showsOtherUser)
        guard probe.showsLocked || probe.showsOtherUser else { return false }
        seen.withLock { $0.lock = true }
        return true
    }

    package var screenStop: Stop? {
        if choices().paused { return .paused }
        if isLocked { return .locked }
        return display().displayAsleep == true ? .displayAsleep : nil
    }

    var changes: SwitchChanges { SwitchChanges { [control] in control.stamp() } }

    var lastDelete: Int {
        guard let request = onFile().discardBuffersRequestedAt else { return 0 }
        return Int(request.timeIntervalSinceReferenceDate * 1000)
    }

    package var soundPaused: Bool { choices().paused || seen.withLock { $0.pause } }

    package var soundAway: Bool { isLocked || seen.withLock { $0.lock } }

    package var microphoneOff: Bool { !choices().microphoneEnabled }

    package var audioEpoch: Int? { isLocked ? nil : gate.audioEpoch }

    package func soundState(callMode: Bool) -> RecordingState {
        var state = choices()
        if seen.withLock({ $0.pause }) { state.paused = true }
        state.callMode = callMode
        return state
    }

    private func soundStop(needsMicrophone: Bool) -> Stop? {
        if soundPaused { return .paused }
        if soundAway { return .locked }
        return needsMicrophone && microphoneOff ? .microphoneOff : nil
    }

    package func record(
        with recorder: AudioRecorder,
        streams: Set<AudioStream>,
        settings: CommandSettings? = nil,
        for length: Duration,
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        wait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> (stop: Stop?, status: String?) {
        let onlyMicrophone = streams == [.mic]
        let callMode = streams.contains(.system)
        if let stop = soundStop(needsMicrophone: onlyMicrophone) { return (stop, nil) }
        var applied = soundState(callMode: callMode)
        await recorder.apply(applied)
        var stop: Stop?
        var failedBefore = false
        do {
            try settings?.refresh()
            try await recorder.start()
            let end = now() + length
            while true {
                stop = soundStop(needsMicrophone: onlyMicrophone)
                if stop != nil { break }
                do {
                    try settings?.refresh()
                    failedBefore = false
                } catch {
                    if failedBefore { throw error }
                    failedBefore = true
                }
                let latest = soundState(callMode: callMode)
                if !latest.paused, latest.microphoneEnabled != applied.microphoneEnabled {
                    applied = latest
                    await recorder.apply(latest)
                }
                let left = end - now()
                if left <= .zero { break }
                try await wait(min(left, Self.checkEvery))
            }
        } catch {
            await recorder.discardBuffered()
            await recorder.stop()
            throw error
        }
        let status = await recorder.statusLine()
        if stop == .paused { await recorder.discardBuffered() }
        await recorder.stop()
        await recorder.waitForChunkHandler()
        return (stop, status)
    }
}

extension CapturePipeline {
    package func follow(_ switches: CommandSwitches, settings: CommandSettings) {
        maySave = { switches.screenStop == nil && settings.isCurrent }
        changes = switches.changes
        discards = { switches.lastDelete }
    }

    package func captureOnce(with settings: CommandSettings) throws -> CaptureOutcome {
        try settings.refresh()
        return try captureOnce()
    }
}
