import Foundation
import RecallCore
import RecallStorage
import os

public actor AudioRecorder: CaptureSource {
    public nonisolated let name = "Audio"

    private let chunkHandler: any AudioChunkHandler
    private let saver: AudioSegmentSaver
    private let recorders: [StreamRecorder]
    private nonisolated let systemInput: SystemAudioInput?
    nonisolated let saveGate: AudioSaveGate
    private nonisolated let lostSound: OSAllocatedUnfairLock<@Sendable (ClosedRange<Date>) -> Void>
    private nonisolated let microphoneGaps: MicrophoneGaps
    private var manualDrain: Task<Void, Never>?
    private var meetingExpiry: Task<Void, Never>?
    private let watchesSleep: Bool
    private var state = RecordingState()
    private var newest = NewestChange()
    private var pausedSpeech: PausedSpeech?
    private var takenClips: Set<AudioSegment.Identity> = []
    private var looksForUnknownFiles = false
    private var reportedNotes: Set<String> = []
    private var lostClips: Set<AudioSegment.Identity> = []
    private var olderParts: [AudioSegment.Identity: AudioChunk] = [:]
    private var started = false
    private var hasStarted = false
    private var asleep = false
    private var queue: ChunkQueue?
    private var sleepObserver: SleepWakeObserver?
    private var startCount = 0
    private var updates = 0
    private var streamsOn: Set<AudioStream> = []
    private var meetingEnd:
        (segments: Set<AudioSegment.Identity>, report: @Sendable (Bool) -> Void)?
    static let quitWait: TimeInterval = 5

    public init(
        context: CaptureContext,
        chunkHandler: (any AudioChunkHandler)? = nil,
        options: AudioRecorderOptions = AudioRecorderOptions(),
        silencedApps: SilencedApps? = nil,
        silencedAppsInBrowserCall: SilencedInBrowserCall? = nil,
        windowEvents: (any WindowEventWatch)? = nil,
        watchesSleep: Bool = true,
        speechCheck: (any SpeechCheck)? = nil,
        reportsStreamCounts: Bool = false,
        isAway: @escaping @Sendable () -> Bool = { false },
        refuses: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false },
        audioEpoch: @escaping @Sendable () -> Int? = { 0 },
        savedControl: @escaping @Sendable () -> RecordingState = { RecordingState(callMode: true) },
        isPaused: @escaping @Sendable () -> Bool = { false },
        isMicrophoneOff: @escaping @Sendable () -> Bool = { false }
    ) {
        let exclusions = context.exclusions
        let silenced = silencedApps ?? { AudioSilence(bundleIDs: exclusions.current.bundleIDs) }
        self.init(
            context: context,
            chunkHandler: chunkHandler,
            inputs: [
                .mic: MicrophoneInput(
                    isAway: { isAway() || isMicrophoneOff() },
                    isPaused: isPaused
                ),
                .system: SystemAudioInput(
                    silencedApps: silenced,
                    silencedAppsInBrowserCall: silencedAppsInBrowserCall,
                    source: ScreenCaptureAudioSource(reportsDelivery: reportsStreamCounts),
                    audioEpoch: audioEpoch,
                    savedControl: savedControl,
                    windowEvents: windowEvents,
                    outputWatch: CoreAudioOutputWatch(),
                    reportsSurveyCounts: reportsStreamCounts
                ),
            ],
            options: options,
            watchesSleep: watchesSleep,
            speechCheck: speechCheck,
            reportsStreamCounts: reportsStreamCounts,
            isAway: isAway,
            refuses: refuses,
            isMicrophoneOff: isMicrophoneOff,
            savedControl: savedControl
        )
    }

    init(
        context: CaptureContext,
        chunkHandler: (any AudioChunkHandler)?,
        inputs: [AudioStream: any AudioInput],
        options: AudioRecorderOptions,
        timing: RetryTiming = .standard,
        workFolder: URL? = nil,
        watchesSleep: Bool = true,
        speechCheck: (any SpeechCheck)? = nil,
        reportsStreamCounts: Bool = false,
        replayCut: ReplayCutRules = .standard,
        busyRetry: BusyRetry = .standard,
        isAway: @escaping @Sendable () -> Bool = { false },
        refuses: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false },
        isMicrophoneOff: @escaping @Sendable () -> Bool = { false },
        savedControl: @escaping @Sendable () -> RecordingState = { RecordingState(callMode: true) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        recentClips: RecentClips = RecentClips()
    ) {
        systemInput = options.streams.contains(.system) ? inputs[.system] as? SystemAudioInput : nil
        let saveGate = AudioSaveGate(savedControl: savedControl)
        self.saveGate = saveGate
        let lostSound = OSAllocatedUnfairLock<@Sendable (ClosedRange<Date>) -> Void>(
            initialState: { _ in }
        )
        self.lostSound = lostSound
        let microphoneGaps = MicrophoneGaps(now: now)
        self.microphoneGaps = microphoneGaps
        let saver = AudioSegmentSaver(
            database: context.database,
            mediaFiles: context.mediaFiles,
            workFolder: workFolder
                ?? AudioSegmentSaver.defaultWorkFolder(for: context.dataDirectory),
            busyRetry: busyRetry,
            recentClips: recentClips
        )
        self.saver = saver
        self.chunkHandler = chunkHandler ?? TranscribingChunkHandler(context: context)
        self.watchesSleep = watchesSleep
        recorders = [AudioStream.mic, .system].compactMap { stream in
            guard options.streams.contains(stream), let input = inputs[stream] else { return nil }
            let isMicrophone = stream == .mic
            return StreamRecorder(
                input: input,
                saver: saver,
                chunker: AudioChunker(stream: stream, rules: options.rules, replayCut: replayCut),
                timing: timing,
                speechCheck: speechCheck,
                saveGate: saveGate,
                gaps: stream == .mic ? microphoneGaps : nil,
                onLoss: { range in
                    if stream == .mic { lostSound.withLock { $0 }(range) }
                },
                reportsStreamCounts: reportsStreamCounts,
                isAway: { isAway() || (isMicrophone && isMicrophoneOff()) },
                refuses: refuses,
                now: now
            )
        }
    }

    package nonisolated func onLostSound(
        _ report: @escaping @Sendable (ClosedRange<Date>) -> Void
    ) {
        lostSound.withLock { $0 = report }
    }

    package static let shortestMicrophoneGap: TimeInterval = AudioChunker.gapTolerance

    package nonisolated func onMicrophoneGap(
        _ report: @escaping @Sendable (ClosedRange<Date>) -> Void
    ) {
        microphoneGaps.onGap(report)
    }

    package nonisolated var openMicrophoneGap: ClosedRange<Date>? { microphoneGaps.open }

    @discardableResult
    package nonisolated func updateMeetingAudio(
        bundleID: String,
        pid: Int32,
        continuing: Bool = false,
        includingPrivateWindows: Bool = false,
        mayWait: Bool = false
    ) -> Bool {
        guard pid > 0, !bundleID.isEmpty, let input = systemInput, !input.meeting.isManual else {
            endMeetingAudio()
            return false
        }
        let previous = input.meeting.generation
        guard
            input.meeting.renew(
                ListedApp(processID: pid, bundleID: bundleID),
                continuing: continuing,
                includingPrivateWindows: includingPrivateWindows,
                mayWait: mayWait
            )
        else { return false }
        if previous != input.meeting.generation, !input.meeting.isEnding { input.discardHeld() }
        Task { await self.reconcileMeetingAudio() }
        return true
    }

    package static let longestUnclearCall: Duration = .seconds(5)

    package nonisolated func waitUnclearMeeting(bundleID: String, pid: Int32) -> Bool {
        guard let input = systemInput,
            input.meeting.waitUnclear(ListedApp(processID: pid, bundleID: bundleID))
        else { return false }
        Task { await self.reconcileMeetingAudio() }
        return true
    }

    package nonisolated func refuseMeetingWait() {
        systemInput?.meeting.refuseWait()
    }

    package nonisolated func isMeetingBlocked(pid: Int32) -> Bool {
        systemInput?.meeting.isBlocked(pid) == true
    }

    package nonisolated func endMeetingAudio() {
        systemInput?.meeting.end()
        if systemInput?.meeting.isManual == false { systemInput?.discardHeld() }
        Task { await self.reconcileMeetingAudio() }
    }

    @discardableResult
    package nonisolated func finishMeetingAudio(
        report: @escaping @Sendable (Bool) -> Void
    ) -> @Sendable () -> Void {
        guard let generation = systemInput?.finishMeeting() else {
            endMeetingAudio()
            report(false)
            return {}
        }
        Task { await self.saveMeetingEnd(generation, report: report) }
        return { [weak systemInput] in
            systemInput?.meeting.closeEnding(generation: generation)
        }
    }

    private func saveMeetingEnd(
        _ generation: Int,
        report: @escaping @Sendable (Bool) -> Void
    ) async {
        await reconcileMeetingAudio()
        var ended: EndedMeeting?
        for recorder in recorders where recorder.stream == .system {
            ended = await recorder.endedMeeting(generation)
        }
        systemInput?.meeting.closeEnding(generation: generation)
        guard let ended, ended.complete, await saver.holds(ended.segments),
            ended.segments.isDisjoint(with: lostClips)
        else {
            report(false)
            return
        }
        meetingEnd = (ended.segments, report)
        report(true)
    }

    private func reconcileMeetingAudio() async {
        meetingExpiry?.cancel()
        if let remaining = systemInput?.meeting.remaining {
            meetingExpiry = Task { [weak self] in
                try? await Task.sleep(for: remaining)
                guard !Task.isCancelled else { return }
                Task { await self?.update() }
            }
        }
        await update()
    }

    public nonisolated var lastSavedMicrophoneEnd: Date? { saver.lastMicEnd }

    public func start() async throws {
        saver.removeLeftovers()
        saveGate.handleSavedDelete()
        saver.rememberClipsFromBefore()
        queue = ChunkQueue(handler: chunkHandler)
        started = true
        hasStarted = true
        asleep = false
        startCount += 1
        if watchesSleep {
            let current = startCount
            sleepObserver = SleepWakeObserver(
                onSleep: { [weak self] in Task { await self?.setAsleep(true, start: current) } },
                onWake: { [weak self] in Task { await self?.setAsleep(false, start: current) } }
            )
        }
        await update()
    }

    public func stop() async {
        started = false
        systemInput?.meeting.end()
        meetingExpiry?.cancel()
        sleepObserver = nil
        await update()
        await manualDrain?.value
        queue?.finish()
        await queue?.waitUntilDone(atMost: Self.quitWait)
    }

    public func waitForChunkHandler() async {
        await queue?.waitUntilDone()
    }

    public func discardBuffered() async {
        meetingEnd = nil
        saveGate.discardSaves()
        saveGate.handleSavedDelete()
        queue?.discardWaiting()
        for recorder in recorders {
            await recorder.discardOpenChunk(answering: saveGate.discardRequests)
        }
        await chunkHandler.discardBuffered()
        saver.forgetMicEnd()
    }

    @discardableResult
    public func saveSpeechAtNextPause(heardBy cutoff: Date) async -> Bool {
        guard started, !asleep, !state.isStopped else { return false }
        var asked = false
        for recorder in recorders where await recorder.cutOpenChunkAtNextPause(heardBy: cutoff) {
            asked = true
        }
        return asked
    }

    func holdsMicrophoneClip(startedBy end: Date) async -> Bool {
        for recorder in recorders where recorder.stream == .mic {
            if await recorder.holdsClip(startedBy: end) { return true }
        }
        return false
    }

    func failedMicrophoneSaves() async -> Int {
        var failed = 0
        for recorder in recorders where recorder.stream == .mic {
            failed += await recorder.failedSaves
        }
        return failed
    }

    public func isHoldingAudio() async -> Bool {
        for recorder in recorders where await recorder.isHoldingAudio {
            return true
        }
        return false
    }

    public func apply(_ state: RecordingState, order: Int) async {
        guard newest.allows(state, order: order) else { return }
        await apply(state)
    }

    public func apply(_ state: RecordingState) async {
        self.state = state
        if state.paused { saveGate.discardSaves() }
        looksForUnknownFiles = state.paused && pausedSpeech == nil && hasStarted
        pausedSpeech = state.paused ? pausedSpeech ?? saver.recentClips.pausedSpeech() : nil
        systemInput?.applyManualMode(state.recordsSystemAudio)
        if state.paused, manualDrain != nil { systemInput?.meeting.useManual(false) }
        if state.isStopped || state.callMode { systemInput?.meeting.end() }
        await update()
    }

    public func statusDetails() async -> [String] {
        guard !(started && asleep) else { return [] }
        var details: [String] = []
        for recorder in recorders {
            details += await recorder.statusDetails()
        }
        return details
    }

    public func statusLine() async -> String {
        var parts: [String] = []
        var saved = 0
        var skipped = 0
        for recorder in recorders {
            let status = started && asleep ? "off (Mac asleep)" : await recorder.status()
            parts.append("\(recorder.stream.rawValue) \(status)")
            saved += await recorder.savedCount
            skipped += await recorder.skippedWithoutSpeech
        }
        parts.append(saved == 1 ? "1 clip saved" : "\(saved) clips saved")
        if skipped > 0 {
            parts.append("\(skipped) without speech not saved")
        }
        return parts.joined(separator: ", ")
    }

    func setAsleep(_ asleep: Bool, start: Int) async {
        guard start == startCount, started else { return }
        self.asleep = asleep
        if asleep { systemInput?.meeting.end() }
        await update()
    }

    private func activeQueue(for stream: AudioStream) -> ChunkQueue? {
        guard started, !asleep, !state.isStopped else { return nil }
        let wanted =
            stream == .mic
            ? state.microphoneEnabled
            : state.callMode || systemInput?.meeting.approvedApp != nil
        guard wanted else { return nil }
        return queue
    }

    private func drainManual(_ recorder: StreamRecorder, meeting: MeetingAudioPermission) async {
        await recorder.turnOff(keepingOpenChunk: true)
        manualDrain = nil
        meeting.useManual(state.callMode)
        if let queue = activeQueue(for: .system) {
            streamsOn.insert(.system)
            await recorder.turnOn(sendingTo: queue, answering: saveGate.discardRequests)
        } else if streamsOn.remove(.system) != nil {
            queue?.finishStretches()
        }
        updateModelRetries()
    }

    private func removeSound(of speech: PausedSpeech) {
        let taken = chunkHandler.takeWaiting(speech.saved.filter(speech.includes))
        takenClips.formUnion(taken.compactMap(\.identity))
        lostClips.formUnion(takenClips)
        for clip in taken where !speech.crosses(clip) { saver.deleteSound(of: clip) }
        let saved = Set(speech.saved.map(\.file))
        let noted = saver.waitingForTheirRows(speech)
        var withoutRows: [String] = speech.beingSaved.map(\.file).filter { !saved.contains($0) }
        withoutRows += noted.map(\.file)
        if looksForUnknownFiles { withoutRows += saver.filesNotKnownYet(speech) }
        looksForUnknownFiles = false
        let gone = Set(chunkHandler.takeWaiting(files: withoutRows))
        for file in gone { saver.discardWithoutRow(file) }
        let report = lostSound.withLock { $0 }
        for clip in noted where gone.contains(clip.file) && reportedNotes.insert(clip.file).inserted
        {
            report(clip.startedAt...max(clip.startedAt, clip.endedAt))
        }
        for clip in taken where speech.crosses(clip) {
            guard let identity = clip.identity else { continue }
            olderParts[identity] = saver.part(of: clip, before: speech.start)
            saver.deleteSound(of: clip)
        }
    }

    private func dropWaiting(_ speech: PausedSpeech, in queue: ChunkQueue) async {
        let taken = takenClips
        var parts = olderParts
        takenClips = []
        olderParts = [:]
        let dropped = await queue.dropWaiting(speech).filter { clip in
            clip.identity.map { !lostClips.contains($0) } ?? false
        }
        let identities = taken.union(dropped.compactMap(\.identity))
        lostClips.formUnion(identities)
        for clip in dropped where speech.crosses(clip) {
            guard let identity = clip.identity, parts[identity] == nil else { continue }
            parts[identity] = saver.part(of: clip, before: speech.start)
        }
        if let meetingEnd, !meetingEnd.segments.isDisjoint(with: identities) {
            meetingEnd.report(false)
        }
        saver.forgetMicEnd()
        let report = lostSound.withLock { $0 }
        for var older in await saver.deleteRows(of: identities, keeping: parts, onLoss: report) {
            older.startsNewStretch = true
            queue.send(older)
        }
    }

    private func update() async {
        let paused = state.paused
        let speech = pausedSpeech
        if let speech, queue != nil { removeSound(of: speech) }
        systemInput?.meeting.setSuspended(
            state.isStopped || asleep || (!started && startCount > 0),
            discarding: paused
        )
        updateModelRetries()
        updates += 1
        let order = updates
        let request = saveGate.discardRequests
        var ended = false
        await withTaskGroup(of: Void.self) { group in
            for recorder in recorders {
                if recorder.stream == .system, let meeting = systemInput?.meeting {
                    let phase = await recorder.phase
                    if manualDrain != nil {
                        if !paused { continue }
                    } else if meeting.isManual, !state.callMode, !paused, phase == .recording {
                        manualDrain = Task { await drainManual(recorder, meeting: meeting) }
                        continue
                    } else {
                        meeting.useManual(state.callMode)
                    }
                }
                if let queue = activeQueue(for: recorder.stream) {
                    streamsOn.insert(recorder.stream)
                    group.addTask {
                        await recorder.turnOn(sendingTo: queue, answering: request, order: order)
                    }
                } else {
                    if streamsOn.remove(recorder.stream) != nil { ended = true }
                    let discards =
                        recorder.stream == .system && systemInput?.meeting.isManual == false
                        && systemInput?.meeting.isEnding == false
                    let keeps = !paused && !discards
                    group.addTask {
                        await recorder.turnOff(
                            keepingOpenChunk: keeps,
                            answering: request,
                            order: order
                        )
                    }
                }
            }
            if let speech, let queue { await dropWaiting(speech, in: queue) }
        }
        if let speech, let queue {
            let hasResumed = order != updates && !state.paused
            if !hasResumed { await dropWaiting(speech, in: queue) }
        } else {
            await saver.finishDeletes()
        }
        if ended, started || streamsOn.isEmpty { queue?.finishStretches() }
        updateModelRetries()
    }

    private func updateModelRetries() {
        chunkHandler.retryModel(
            whileRecording: started && !asleep && !state.isStopped && !recorders.isEmpty
        )
    }
}
