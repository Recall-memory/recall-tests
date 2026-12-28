import Foundation
import RecallCore
import RecallStorage

actor StreamRecorder {
    enum Phase: Equatable {
        case off
        case recording
        case notConnected
        case needsPermission(String)
        case waiting(String)
    }

    nonisolated let stream: AudioStream
    private let input: any AudioInput
    private let saver: AudioSegmentSaver
    private let timing: RetryTiming
    private let speechCheck: (any SpeechCheck)?
    private let previews: PreviewAudioGate
    private let saveGate: AudioSaveGate?
    private let gaps: MicrophoneGaps?
    private let onLoss: @Sendable (ClosedRange<Date>) -> Void
    private let isAway: @Sendable () -> Bool
    private let refuses: @Sendable (ContinuousClock.Instant) -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private var chunker: AudioChunker
    private var queue: ChunkQueue?

    private(set) var phase = Phase.off
    private(set) var savedCount = 0
    private(set) var skippedWithoutSpeech = 0
    private let reportsStreamCounts: Bool
    private var processedSamples = 0
    private var discards = 0
    private var answeredDiscards = 0
    private var incompleteMeeting: Int?
    private var lastSaveError: String?
    private(set) var failedSaves = 0
    private var inputGeneration = 0
    private var wanted = false
    private var lastOrder = 0
    private var running = false
    private var stopDuringStart: String?
    private var discardOnStop = false
    private var startsNewStretch = false
    private var checking: (since: Date, session: Int, discards: Int)?
    private var busy = false
    private var starting = false
    private var askedInputAt: ContinuousClock.Instant?
    private var closing = false
    private var session = 0
    private var runningSince: ContinuousClock.Instant?
    private var discardedUntil: ContinuousClock.Instant?
    private var offSince: ContinuousClock.Instant?
    private var offDuringStart: [Range<ContinuousClock.Instant>] = []
    private var failuresInARow = 0
    private var quickRestarts = 0
    private var runSamples = 0
    private var samplesIn: AsyncStream<AudioSamples?>.Continuation?
    private var drainTask: Task<Void, Never>?
    private var recentlyHeard: [HeardPiece] = []
    private var endClips: [MeetingClip] = []
    private var endedMeetings: [Int: EndedMeeting] = [:]
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var retryTask: Task<Void, Never>?

    init(
        input: any AudioInput,
        saver: AudioSegmentSaver,
        chunker: AudioChunker,
        timing: RetryTiming,
        speechCheck: (any SpeechCheck)? = nil,
        previews: PreviewAudioGate = .shared,
        saveGate: AudioSaveGate? = nil,
        gaps: MicrophoneGaps? = nil,
        onLoss: @escaping @Sendable (ClosedRange<Date>) -> Void = { _ in },
        reportsStreamCounts: Bool = false,
        isAway: @escaping @Sendable () -> Bool,
        refuses: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.stream = chunker.stream
        self.input = input
        self.saver = saver
        self.chunker = chunker
        self.timing = timing
        self.speechCheck = chunker.rules.gatesOnSpeech ? speechCheck : nil
        self.previews = previews
        self.saveGate = saveGate
        self.gaps = gaps
        self.onLoss = onLoss
        self.reportsStreamCounts = reportsStreamCounts
        self.isAway = isAway
        self.refuses = refuses
        self.now = now
        if reportsStreamCounts { self.chunker.enableGateCounts() }
    }

    private func isOutdated(_ order: Int?) -> Bool {
        guard let order else { return false }
        guard order >= lastOrder else { return true }
        lastOrder = order
        return false
    }

    func turnOn(
        sendingTo queue: ChunkQueue,
        answering request: Int = 0,
        order: Int? = nil
    ) async {
        guard !isOutdated(order) else { return }
        if answer(request) { discardWhatWasHeard() }
        self.queue = queue
        if !wanted, starting {
            if discardOnStop {
                discardWhatWasHeard()
                discardOnStop = false
            } else if let offSince {
                offDuringStart.append(offSince..<max(offSince, now()))
            }
        }
        offSince = nil
        wanted = true
        gaps?.turnOn()
        if running || retryTask != nil, inputGeneration != input.bufferedGeneration {
            retryTask?.cancel()
            retryTask = nil
            await stopInput(keepingOpenChunk: false)
        }
        guard !running, !busy, retryTask == nil else { return }
        await tryStart()
    }

    func turnOff(
        keepingOpenChunk wantsChunk: Bool,
        answering request: Int = 0,
        order: Int? = nil
    ) async {
        guard !isOutdated(order) else { return }
        let keep = !answer(request) && wantsChunk
        if wanted, starting { offSince = now() }
        wanted = false
        gaps?.turnOff()
        if !keep {
            discardOnStop = true
            discards += 1
            if stream == .system { chunker.discard() }
        }
        retryTask?.cancel()
        retryTask = nil
        await stopInput(keepingOpenChunk: keep)
        if wanted {
            await tryStart()
        } else {
            phase = .off
            if busy, !starting {
                await withCheckedContinuation { stopWaiters.append($0) }
            }
        }
    }

    var isHoldingAudio: Bool { chunker.isHoldingAudio }

    func holdsClip(startedBy end: Date) -> Bool {
        if let since = chunker.openSince, since <= end { return true }
        guard let checking, checking.session == session, checking.discards == discards
        else { return false }
        return checking.since <= end
    }

    func endedMeeting(_ generation: Int) async -> EndedMeeting? {
        if busy, !starting {
            await withCheckedContinuation { stopWaiters.append($0) }
        }
        return endedMeetings.removeValue(forKey: generation)
    }

    private func answer(_ request: Int) -> Bool {
        guard request > answeredDiscards else { return false }
        answeredDiscards = request
        discards += 1
        dropChunk()
        return true
    }

    private func dropChunk() {
        if let range = chunker.heldSpeech { onLoss(range) }
        chunker.discard()
        incompleteMeeting = inputGeneration
    }

    func discardOpenChunk(answering request: Int = 0) {
        _ = answer(request)
        discards += 1
        dropChunk()
        discardWhatWasHeard()
    }

    private func discardWhatWasHeard() {
        input.discardHeld()
        discardedUntil = now()
    }

    func cutOpenChunkAtNextPause(heardBy cutoff: Date) -> Bool {
        guard wanted, running, !discardOnStop else { return false }
        return chunker.cutAtNextPause(heardBy: cutoff)
    }

    func statusDetails() -> [String] {
        guard case .recording = phase else { return [] }
        guard reportsStreamCounts else { return input.statusDetails() }
        let counts =
            "\(stream.rawValue) totals: processed samples \(processedSamples), "
            + "skipped for no speech \(skippedWithoutSpeech), saved clips \(savedCount)"
        var details = input.statusDetails() + [counts]
        if let gates = chunker.gates, gates.frames > 0 { details.append(gates.line) }
        return details
    }

    private var isInputSilent: Bool {
        guard let askedInputAt else { return false }
        return now() - askedInputAt >= (stream == .mic ? .seconds(10) : .seconds(30))
    }

    func status() -> String {
        guard !isInputSilent, wanted || !input.isStillClosing else { return "not answering" }
        if askedInputAt != nil, !wanted { return "still closing" }
        let text: String
        switch phase {
        case _ where closing && stream == .system: text = "stopping"
        case .off: text = "off"
        case .recording where !running && stream == .system: text = "off"
        case .recording:
            let note = input.statusNote()
            if let reason = input.savingNothing() {
                text =
                    "saving nothing ("
                    + ([reason] + [note].compactMap { $0 }).joined(separator: "; ") + ")"
            } else {
                text = note.map { "recording (\($0))" } ?? "recording"
            }
        case .notConnected: text = "not connected"
        case .needsPermission(let name): text = "needs \(name) permission"
        case .waiting(let reason): text = "waiting to retry (\(reason))"
        }
        guard let lastSaveError else { return text }
        return "\(text), last save failed: \(lastSaveError)"
    }

    func retryAfterWait() async {
        guard !Task.isCancelled else { return }
        await tryStart()
    }

    private func tryStart() async {
        retryTask = nil
        while wanted, !running, !busy {
            inputGeneration = input.bufferedGeneration
            if input.allowsBufferedAudio(generation: inputGeneration) {
                await startAttempt()
            }
            if inputGeneration != input.bufferedGeneration {
                retryTask?.cancel()
                retryTask = nil
                continue
            }
            if !running, retryTask == nil { phase = .off }
            return
        }
    }

    private func startAttempt() async {
        if case .missing(let name) = input.permission() {
            phase = .needsPermission(name)
            scheduleRetry(after: timing.permissionCheck)
            return
        }
        busy = true
        starting = true
        defer {
            busy = false
            starting = false
        }
        session += 1
        stopDuringStart = nil
        discardOnStop = false
        offSince = nil
        offDuringStart = []
        let current = session
        let (pieces, continuation) = AsyncStream.makeStream(of: AudioSamples?.self)
        let previews = self.previews
        let gaps = self.gaps
        let isAway = self.isAway
        let stream = self.stream
        askedInputAt = now()
        defer { askedInputAt = nil }
        if let gaps {
            let hasMicrophone = await input.hasDevice()
            guard wanted, session == current,
                input.allowsBufferedAudio(generation: inputGeneration)
            else {
                continuation.finish()
                return
            }
            gaps.starting(hasMicrophone: hasMicrophone)
        }
        do {
            try await input.start(
                generation: inputGeneration,
                isAway: isAway,
                onSamples: { [weak input = self.input] batch in
                    guard !isAway() else {
                        gaps?.away()
                        continuation.yield(nil)
                        return
                    }
                    if batch.startsAfterGap {
                        gaps?.away()
                        continuation.yield(nil)
                    }
                    guard let excluded = previews.excludedParts(of: batch, in: stream) else {
                        gaps?.hear(batch)
                        continuation.yield(batch)
                        return
                    }
                    if excluded.count == batch.partCount {
                        input?.missed(batch.samples[...])
                        continuation.yield(nil)
                        return
                    }
                    var inGap = false
                    for index in 0..<batch.partCount {
                        let part = batch.part(index)
                        if excluded.contains(index) {
                            input?.missed(batch.samples[part.range])
                            if !inGap { continuation.yield(nil) }
                            inGap = true
                        } else {
                            inGap = false
                            gaps?.hear(part)
                            continuation.yield(
                                AudioSamples(
                                    samples: Array(batch.samples[part.range]),
                                    startedAt: part.startedAt,
                                    heardAt: part.heardAt
                                )
                            )
                        }
                    }
                },
                onStop: { [weak self] reason in
                    Task { await self?.inputStopped(reason, session: current) }
                }
            )
        } catch {
            continuation.finish()
            guard wanted, input.allowsBufferedAudio(generation: inputGeneration) else { return }
            if error is SurveyStillRunning,
                input.savePermission(generation: inputGeneration).automatic
            {
                phase = .waiting("\(error)")
                scheduleRetry(after: timing.afterInterruption)
                return
            }
            if stream == .mic, case AudioInputError.noDevice = error {
                failuresInARow = 0
                phase = .notConnected
                scheduleRetry(after: timing.microphoneCheck)
                return
            }
            failuresInARow += 1
            quickRestarts = timing.quickRestarts
            phase = .waiting("\(error)")
            scheduleRetry(after: timing.delay(afterFailures: failuresInARow))
            return
        }
        askedInputAt = nil
        let startedLate = input.startedLate(generation: inputGeneration)
        guard wanted, input.allowsBufferedAudio(generation: inputGeneration) else {
            askedInputAt = now()
            closing = true
            await input.stop()
            closing = false
            continuation.finish()
            if wanted, inputGeneration == input.bufferedGeneration {
                scheduleRetry(after: timing.afterInterruption)
            }
            return
        }
        if startedLate { incompleteMeeting = inputGeneration }
        input.beginBuffering(generation: inputGeneration)
        running = true
        discardOnStop = false
        runningSince = now()
        runSamples = 0
        samplesIn = continuation
        phase = .recording
        drainTask = Task { await self.drain(pieces, session: current) }
        if let reason = stopDuringStart {
            stopDuringStart = nil
            Task { await self.inputStopped(reason, session: current) }
        }
    }

    private func stopInput(keepingOpenChunk keep: Bool) async {
        guard running, !busy else { return }
        busy = true
        closing = true
        defer {
            closing = false
            input.endBuffering(generation: inputGeneration)
            input.closeMeetingEnd(generation: inputGeneration)
            endClips = []
            busy = false
            for waiter in stopWaiters { waiter.resume() }
            stopWaiters.removeAll()
        }
        running = false
        guard input.endingThrough(generation: inputGeneration) == nil else {
            let before = discards
            let ending = Task { await endMeeting(discardsBefore: before) }
            endedMeetings[inputGeneration] = await ending.value
            return
        }
        askedInputAt = now()
        await input.stop()
        askedInputAt = nil
        samplesIn?.finish()
        samplesIn = nil
        let drain = drainTask
        drainTask = nil
        if keep {
            await drain?.value
            if discardOnStop {
                chunker.discard()
            } else if let chunk = chunker.finish() {
                await save(chunk)
            }
            reportShortSpeech()
        } else {
            session += 1
            drain?.cancel()
            chunker.discard()
        }
    }

    private func endMeeting(discardsBefore before: Int) async -> EndedMeeting {
        let check = await input.stopAtMeetingEnd(generation: inputGeneration)
        samplesIn?.finish()
        samplesIn = nil
        let drain = drainTask
        drainTask = nil
        await drain?.value
        var ended = EndedMeeting(
            complete: check == .complete && !chunker.holdsTooLittleSpeech
                && incompleteMeeting != inputGeneration
        )
        if check != .unsafe, before == discards {
            let chunk = chunker.finish()
            reportShortSpeech()
            if let chunk { await save(chunk) }
        }
        guard check != .unsafe, before == discards,
            let through = input.endingThrough(generation: inputGeneration)
        else {
            chunker.discard()
            return EndedMeeting(complete: false)
        }
        let permission = input.endingPermission(generation: inputGeneration)
        var cuts: [[Float]] = []
        for clip in endClips {
            guard clip.discards == discards else {
                ended.complete = false
                continue
            }
            let (chunk, cut) = clip.ending(
                by: through,
                shortest: chunker.rules.shortestFinalChunk
            )
            cuts.append(cut)
            guard let chunk else { continue }
            switch write(chunk, outcome: clip.outcome, permission: permission) {
            case .saved(let identity): if let identity { ended.segments.insert(identity) }
            case .refused, .failed: ended.complete = false
            }
        }
        for cut in cuts where ended.complete {
            if await hearsSpeech(in: cut) { ended.complete = false }
        }
        return ended
    }

    private func hearsSpeech(in cut: [Float]) async -> Bool {
        let rate = Double(AudioChunk.transcriptionSampleRate)
        let frame = Int(chunker.rules.frameLength * rate)
        let gate = chunker.rules.silenceGate ?? -50
        let loud = stride(from: 0, to: cut.count, by: frame).filter {
            cut[$0..<min($0 + frame, cut.count)].decibels >= gate
        }
        guard Double(loud.count * frame) >= chunker.rules.leastSpeech * rate else { return false }
        if case .noSpeech = await judge(cut) { return false }
        return true
    }

    private var isEndingMeeting: Bool {
        input.endingThrough(generation: inputGeneration) != nil
    }

    private func inputStopped(_ reason: String, session stopped: Int) async {
        guard stopped == session else { return }
        guard running else {
            stopDuringStart = reason
            return
        }
        await stopInput(keepingOpenChunk: input.allowsBufferedAudio(generation: inputGeneration))
        guard wanted else { return }
        guard input.allowsBufferedAudio(generation: inputGeneration) else {
            await tryStart()
            return
        }
        if heardSteadyAudio || failuresInARow == 0 {
            failuresInARow = 1
            quickRestarts = 0
        } else if stream == .mic, failuresInARow == 1, quickRestarts < timing.quickRestarts {
            quickRestarts += 1
        } else {
            failuresInARow += 1
        }
        phase = .waiting(reason)
        scheduleRetry(
            after: failuresInARow == 1
                ? timing.afterInterruption : timing.delay(afterFailures: failuresInARow)
        )
    }

    private var heardSteadyAudio: Bool {
        stream == .mic
            && Double(runSamples) / Double(AudioChunk.transcriptionSampleRate) >= timing.steadyAudio
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard wanted, input.allowsBufferedAudio(generation: inputGeneration) else {
            phase = .off
            return
        }
        incompleteMeeting = inputGeneration
        retryTask?.cancel()
        retryTask = Task { [weak self, wait = timing.wait] in
            await wait(delay)
            await self?.retryAfterWait()
        }
    }

    private func drain(_ pieces: AsyncStream<AudioSamples?>, session drained: Int) async {
        var interrupted = false
        for await batch in pieces {
            guard let batch else {
                interrupted = true
                continue
            }
            for index in 0..<batch.partCount {
                guard drained == session else { return }
                guard input.allowsBufferedAudio(generation: inputGeneration) || isEndingMeeting
                else {
                    chunker.discard()
                    continue
                }
                let piece = batch.part(index)
                guard discardedUntil.map({ piece.heardAt >= $0 }) ?? true else { continue }
                guard !wasOff(piece) else {
                    interrupted = true
                    continue
                }
                guard !refuses(piece.heardAt) else {
                    interrupted = true
                    noteRefused(piece, of: batch)
                    await closeClip()
                    continue
                }
                guard !discardOnStop else {
                    chunker.discard()
                    continue
                }
                if failuresInARow > 0, let runningSince, now() - runningSince > .seconds(30) {
                    failuresInARow = 0
                }
                if interrupted {
                    interrupted = false
                    let chunk = chunker.finish()
                    reportShortSpeech()
                    if let chunk {
                        await save(chunk)
                        guard drained == session, !discardOnStop,
                            discardedUntil.map({ piece.heardAt >= $0 }) ?? true
                        else { continue }
                    }
                    startsNewStretch = true
                }
                if reportsStreamCounts { processedSamples += piece.range.count }
                runSamples += piece.range.count
                remember(piece)
                let finished = chunker.appendSlice(
                    batch.samples[piece.range],
                    startingAt: piece.startedAt
                )
                reportShortSpeech()
                for chunk in finished {
                    guard drained == session, !discardOnStop else { break }
                    await save(chunk)
                }
                if drained == session, !discardOnStop { await saveReplayCut() }
            }
        }
    }

    private func noteRefused(_ piece: AudioSamples.Part, of batch: AudioSamples) {
        let end = input.endingThrough(generation: inputGeneration)
        guard end.map({ piece.heardAt < $0 }) ?? true,
            batch.samples[piece.range].decibels >= chunker.rules.silenceGate ?? -50
        else { return }
        incompleteMeeting = inputGeneration
    }

    private func closeClip() async {
        guard !discardOnStop else {
            chunker.discard()
            return
        }
        let chunk = chunker.finish()
        reportShortSpeech()
        if let chunk { await save(chunk) }
        startsNewStretch = true
    }

    private func reportShortSpeech() {
        guard let range = chunker.takeSpeechTooShortToKeep() else { return }
        incompleteMeeting = inputGeneration
        onLoss(range)
    }

    private enum Judged {
        case kept(SpeechOutcome?, heardSpeech: Bool)
        case noSpeech
        case invalidated
    }

    private func judge(_ samples: [Float]) async -> Judged {
        guard let speechCheck else { return .kept(nil, heardSpeech: true) }
        var outcome: SpeechOutcome?
        let before = (session, discards)
        chunker.gates?.checks += 1
        chunker.gates?.pending += 1
        let verdict: SpeechVerdict
        if chunker.gates != nil, let detailed = speechCheck as? any DetailedSpeechCheck {
            let result = await detailed.outcome(on: samples)
            outcome = result
            verdict = result.verdict
        } else {
            verdict = await speechCheck.verdict(on: samples)
        }
        chunker.gates?.pending -= 1
        guard before == (session, discards) else {
            chunker.gates?.invalidated += 1
            return .invalidated
        }
        return verdict == .noSpeech ? .noSpeech : .kept(outcome, heardSpeech: verdict == .speech)
    }

    private func saveReplayCut() async {
        guard let head = chunker.replayCutHead else { return }
        let window = max(1, speechCheck?.windowSamples ?? 1)
        let whole = head.prefix(head.count - head.count % window)
        guard !whole.isEmpty else {
            chunker.skipReplayCut()
            return
        }
        switch await judge(Array(whole)) {
        case .kept(let outcome, heardSpeech: true):
            if let chunk = chunker.cutForReplay() { store(chunk, outcome: outcome) }
        case .kept, .noSpeech:
            chunker.skipReplayCut()
        case .invalidated:
            return
        }
    }

    private func remember(_ piece: AudioSamples.Part) {
        guard stream == .system else { return }
        let oldest =
            piece.heardUntil - MeetingAudioPermission.lifetime * 2
            - AudioRecorder.longestUnclearCall
        recentlyHeard.removeAll { $0.until < oldest }
        recentlyHeard.append(HeardPiece(from: piece.heardAt, until: piece.heardUntil))
    }

    private func wasOff(_ piece: AudioSamples.Part) -> Bool {
        offDuringStart.contains {
            piece.heardAt < $0.upperBound && piece.heardUntil > $0.lowerBound
        }
    }

    private func save(_ chunk: AudioChunk) async {
        let before = (session, discards)
        checking = (chunk.startedAt, session, discards)
        defer {
            if let checking, (checking.session, checking.discards) == before {
                self.checking = nil
            }
        }
        var outcome: SpeechOutcome?
        if !chunk.skipsSpeechCheck {
            switch await judge(chunk.samples) {
            case .kept(let known, _):
                outcome = known
            case .noSpeech:
                skippedWithoutSpeech += 1
                return
            case .invalidated:
                onLoss(chunk.range)
                return
            }
        }
        store(chunk, outcome: outcome)
    }

    private func store(_ chunk: AudioChunk, outcome: SpeechOutcome?) {
        let clip = MeetingClip(
            chunk: chunk,
            outcome: outcome,
            heard: recentlyHeard,
            samplesAfter: chunker.heldSamples,
            discards: discards
        )
        guard !isEndingMeeting else {
            endClips.append(clip)
            return
        }
        let permission = input.savePermission(generation: inputGeneration)
        switch write(chunk, outcome: outcome, permission: permission) {
        case .saved, .failed(kept: true): return
        case .failed(kept: false):
            incompleteMeeting = inputGeneration
            onLoss(chunk.range)
        case .refused where isEndingMeeting: endClips.append(clip)
        case .refused:
            onLoss(chunk.range)
            dropChunk()
        }
    }

    private enum Written {
        case saved(AudioSegment.Identity?)
        case refused
        case failed(kept: Bool)
    }

    private func write(
        _ chunk: AudioChunk,
        outcome: SpeechOutcome?,
        permission allowed: AudioSavePermission
    ) -> Written {
        let permission =
            saveGate?.permission(
                startedAt: chunk.startedAt,
                answered: answeredDiscards,
                input: allowed
            ) ?? allowed
        var kept = false
        do {
            let segment = try saver.save(chunk, permission: permission, onKept: { kept = true })
            var saved = chunk
            saved.audioSegment = segment
            saved.startsNewStretch = startsNewStretch
            if queue?.send(saved) == true { startsNewStretch = false }
            savedCount += 1
            if let outcome { chunker.gates?.saved(outcome) }
            lastSaveError = nil
            return .saved(segment.identity)
        } catch is CancellationError {
            return .refused
        } catch {
            chunker.gates?.saveFailures += 1
            lastSaveError = "\(error)"
            failedSaves += 1
            AudioLog.logger.error(
                "could not save audio: \(String(describing: error), privacy: .public)"
            )
            return .failed(kept: kept)
        }
    }
}
