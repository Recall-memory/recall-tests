import Foundation
import RecallAudio
import RecallCore
import RecallScreen
import RecallStorage
import os

struct SoundWindowMemory: Sendable {
    private let ordinary = WindowRecords()
    private let inBrowserCall = WindowRecords()

    func records(for browser: CallBrowser?) -> WindowRecords {
        guard browser != nil else { return ordinary }
        inBrowserCall.addMissing(from: ordinary)
        return inBrowserCall
    }
}

public actor LiveSources {
    public struct Report: Equatable, Sendable {
        public var running: Bool
        public var stillStopping: [String]
        public var trouble: SourceTrouble
        public var pauseConfirmed: Bool
    }

    public static let stopTimeout: TimeInterval = 10
    public static let answerTimeout: TimeInterval = 10
    static let setAsideDiscardTimeout: TimeInterval = 2
    static let statusTimeout: TimeInterval = 2

    private enum Call: Sendable { case start, change, ask }
    static let longestRetryWait: TimeInterval = 15
    public static let firstStartRetry: TimeInterval = 2
    public static let longestStartRetry: TimeInterval = 60

    private struct Retry {
        let at: Date
        var asks: [(ranges: [ClosedRange<Date>], isWanted: @Sendable () async -> Bool)]
        let task: Task<Void, Never>
    }

    private struct StartRetry {
        let run: Int
        var failures: Int
        var delay: TimeInterval?
        var timer: Task<Void, Never>?
    }

    public nonisolated let sources: [any CaptureSource]
    private nonisolated let reporters: [any StatusSource]
    private var observation: RecordingObservation?
    private var failures: [String: String] = [:]
    private var lastWork: Task<Void, Never>?
    private var changes = 0
    private var handledDiscardRequest: Date?
    private let onDiscard: @Sendable (Date?) -> Void
    private let stopWait: @Sendable (TimeInterval) async throws -> Void
    private var started = false
    private var followsWhileStopped = false
    private var startedControl: RecordingControl?
    private var stillStopping: Set<Int> = []
    private var confirmedPaused: Set<Int> = []
    private var lateStops: [Int: Task<Void, Never>] = [:]
    private var notAnswering: [Int: UUID] = [:]
    private var pending: [Int: Task<(any Error)?, Never>] = [:]
    private var unread: [ObjectIdentifier: UUID] = [:]
    private var silent: Set<ObjectIdentifier> = []
    private var lastRead: [ObjectIdentifier: (text: String, details: [String])] = [:]
    private let answerWait: @Sendable (TimeInterval) async throws -> Void
    private var changeHandler: (@Sendable () -> Void)?
    private var startRetries: [Int: StartRetry] = [:]
    private nonisolated let startRuns = OSAllocatedUnfairLock(initialState: 0)
    private var screenHolds: [@Sendable () -> Void] = []
    private var retry: Retry?
    private var retryDrops = 0
    private let now: @Sendable () -> Date
    private let retryWait: @Sendable (TimeInterval) async -> Void
    private let startRetryWait: @Sendable (TimeInterval) async throws -> Void

    public init(
        sources: [any StatusSource],
        onDiscard: @escaping @Sendable (Date?) -> Void = { _ in },
        stopWait: @escaping @Sendable (TimeInterval) async throws -> Void = Waits.seconds,
        now: @escaping @Sendable () -> Date = { Date() },
        retryWait: @escaping @Sendable (TimeInterval) async -> Void = Waits.secondsUnlessCancelled,
        startRetryWait: @escaping @Sendable (TimeInterval) async throws -> Void = Waits.seconds,
        answerWait: @escaping @Sendable (TimeInterval) async throws -> Void = Waits.seconds
    ) {
        self.reporters = sources
        self.sources = sources.compactMap { $0 as? any CaptureSource }
        self.stopWait = stopWait
        self.onDiscard = onDiscard
        self.now = now
        self.retryWait = retryWait
        self.startRetryWait = startRetryWait
        self.answerWait = answerWait
    }

    public func onChange(_ handler: @escaping @Sendable () -> Void) {
        changeHandler = handler
    }

    public func report() async -> Report {
        var lines: [String] = []
        for source in sources
        where (started || followsWhileStopped) && SourceTrouble.sources.contains(source.name) {
            lines.append(await line(of: source).text)
        }
        var stillStopping = unclosed.map { sources[$0].name }
        let isClosing = lines.contains {
            $0.hasPrefix("Audio: ") && $0.contains(" still closing")
        }
        if followsWhileStopped || startedControl?.currentOrPaused().paused == true,
            !stillStopping.contains("Audio"),
            followsWhileStopped && isClosing
                || lines.contains(where: {
                    $0.hasPrefix("Audio: ") && $0.contains(" not answering")
                })
        {
            stillStopping.append("Audio")
        }
        return Report(
            running: started,
            stillStopping: stillStopping,
            trouble: SourceTrouble(lines: started ? lines : []),
            pauseConfirmed: stillStopping.isEmpty && !isClosing
                && (!started || confirmedPaused.isSuperset(of: sources.indices))
        )
    }

    private var unclosed: [Int] {
        guard startedControl?.currentOrPaused().paused == true else {
            return stillStopping.sorted()
        }
        return stillStopping.union(notAnswering.keys).sorted()
    }

    public func pauseSeen(_ state: RecordingState) async {
        guard let control = startedControl else { return }
        await controlChanged(control, seen: state)
    }

    package func followRequestsWhileStopped() async {
        await inOrder { await self.followWhileStopped() }
    }

    package func followLastRequest() async {
        await inOrder { await self.followLast() }
    }

    private func followLast() async {
        guard followsWhileStopped, let control = startedControl else { return }
        await followStopped(currentState(control))
    }

    private func followStopped(_ state: RecordingState) async {
        if state.paused {
            for index in sources.indices { await applyOne(index, state) }
        }
        await discardIfAsked(state)
    }

    private func followWhileStopped() async {
        guard !started, let control = startedControl else { return }
        followsWhileStopped = true
        if observation == nil {
            observation = control.observeReads { [weak self] seen in
                Task { await self?.controlChanged(control, seen: seen) }
            }
        }
        await followStopped(currentState(control))
    }

    func controlChanged(_ control: RecordingControl, seen: RecordingState?) async {
        pauseAhead(control, seen: seen)
        await follow(control)
    }

    private func pauseAhead(_ control: RecordingControl, seen: RecordingState?) {
        let current = control.currentOrPaused()
        let state = current.paused ? current : seen ?? current
        guard state.paused else { return }
        for index in sources.indices {
            sendAside(state, to: index)
        }
    }

    private func sendAside(_ state: RecordingState, to index: Int) {
        let source = sources[index]
        let order = nextChange()
        Task {
            await source.apply(state, order: order)
            await self.inOrder { await self.followNewest(index, after: state) }
        }
    }

    private func followNewest(_ index: Int, after state: RecordingState) async {
        guard started, let control = startedControl else { return }
        let current = currentState(control)
        if current != state { await applyOne(index, current) }
    }

    private func nextChange() -> Int {
        changes += 1
        return changes
    }

    public func lateStopsFinished() async {
        for task in lateStops.values {
            await task.value
        }
    }

    package static func soundRules(
        _ list: LiveExclusions,
        windows: any WindowEventWatch,
        read: @escaping @Sendable (ExclusionList, CallBrowser?) async -> AudioSilence
    ) -> (
        silencedApps: SilencedApps, inBrowserCall: SilencedInBrowserCall,
        events: any WindowEventWatch
    ) {
        (
            { await read(list.current, nil) },
            { bundleID, processID in
                var rules = list.current
                rules.recordsPrivateWindows = true
                rules.recordsUnverifiedBrowserAudio = true
                return await read(
                    rules,
                    CallBrowser(bundleID: bundleID, processID: processID)
                )
            },
            ListChangeEvents(windows, list: list)
        )
    }

    public static func standard(
        context: CaptureContext,
        screenText: ScreenTextSource,
        isAway: @escaping @Sendable () -> Bool = { false },
        audioAway: @escaping @Sendable () -> Bool = { false },
        refusesSound: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false },
        audioEpoch: @escaping @Sendable () -> Int? = { 0 },
        savedControl: @escaping @Sendable () -> RecordingState = { RecordingState(callMode: true) },
        isPaused: @escaping @Sendable () -> Bool = { false },
        isMicrophoneOff: @escaping @Sendable () -> Bool = { false },
        frames: RecentFrames? = nil,
        liveCoverage: CaptureCoverage? = nil
    ) -> [any StatusSource] {
        guard let launch = VerificationLaunch.current else { return [] }
        let detection = BrowserDetection(config: context.config)
        let transcription = TranscribingChunkHandler(context: context)
        let memory = SoundWindowMemory()
        let sound = soundRules(
            context.exclusions,
            windows: BrowserWindowEvents(
                host: LiveBrowserWatchHost(detection: detection, live: context.exclusions)
            )
        ) {
            await SystemAudioPrivacy.silence(
                exclusions: $0,
                browser: $1,
                memory: memory.records(for: $1),
                detection: detection
            )
        }
        return [
            screenText,
            AudioRecorder(
                context: context,
                chunkHandler: transcription,
                options: launch.audio,
                silencedApps: sound.silencedApps,
                silencedAppsInBrowserCall: sound.inBrowserCall,
                windowEvents: sound.events,
                watchesSleep: false,
                speechCheck: SileroSpeechCheck(),
                reportsStreamCounts: VerificationLaunch.marked,
                isAway: audioAway,
                refuses: refusesSound,
                audioEpoch: audioEpoch,
                savedControl: savedControl,
                isPaused: isPaused,
                isMicrophoneOff: isMicrophoneOff
            ),
            FrameRecorder(
                context: context,
                isAway: isAway,
                recentFrames: frames,
                reportsSurveyCounts: VerificationLaunch.marked,
                liveCoverage: liveCoverage,
                savedControl: savedControl
            ),
            TranscriptionStatusSource(handler: transcription, database: context.database),
        ]
    }

    public func start(control: RecordingControl) async {
        await inOrder { await self.startNow(control: control) }
    }

    private func startNow(control: RecordingControl) async {
        dropStartRetries()
        observation?.cancel()
        let watcher = control.observeReads { [weak self] seen in
            Task { await self?.controlChanged(control, seen: seen) }
        }
        observation = watcher
        followsWhileStopped = false
        let state = watcher.initial
        handledDiscardRequest = state.discardBuffersRequestedAt
        startedControl = control
        for index in sources.indices where !isSetAside(index) {
            await startOne(index, control: control)
        }
        started = true
    }

    private func isSetAside(_ index: Int) -> Bool {
        stillStopping.contains(index) || notAnswering[index] != nil
    }

    private func startOne(_ index: Int, control: RecordingControl) async {
        let source = sources[index]
        let state = currentState(control)
        let order = nextChange()
        confirmedPaused.remove(index)
        let answer = await answer(from: index, .start) {
            await source.apply(state, order: order)
            try await source.start()
        }
        switch answer {
        case .success:
            startWorked(index)
            if state.paused { confirmedPaused.insert(index) }
        case .failure(let error):
            startFailed(index, because: error)
            confirmedPaused.insert(index)
        case nil: break
        }
    }

    private func answer<Value: Sendable>(
        from index: Int,
        _ call: Call,
        _ work: @escaping @Sendable () async throws -> Value
    ) async -> Result<Value, any Error>? {
        let working = Task { try await work() }
        let ended = Task { () -> (any Error)? in
            guard case .failure(let error) = await working.result else { return nil }
            return error
        }
        let inTime = await StopDeadline.finishes(
            Task { _ = await ended.value },
            within: Self.answerTimeout,
            wait: answerWait
        )
        guard !inTime else { return await working.result }
        let id = UUID()
        notAnswering[index] = id
        pending[index] = ended
        Task {
            let error = await ended.value
            await self.inOrder { await self.answeredLate(index, id: id, call, error) }
        }
        changeHandler?()
        return nil
    }

    private func answeredLate(_ index: Int, id: UUID, _ call: Call, _ error: (any Error)?) async {
        guard notAnswering[index] == id else { return }
        notAnswering[index] = nil
        pending[index] = nil
        defer { changeHandler?() }
        guard started, let control = startedControl else { return }
        if call == .start {
            if let error {
                startFailed(index, because: error)
                confirmedPaused.insert(index)
                if !screenHolds.isEmpty, screen.contains(index) {
                    _ = await finishScreenRestart(control)
                }
                return
            }
            startWorked(index)
        }
        if !screenHolds.isEmpty, screen.contains(index) {
            _ = await finishScreenRestart(control)
        } else {
            await applyOne(index, currentState(control))
        }
        await followStartRetries(currentState(control))
    }

    private func applyOne(_ index: Int, _ state: RecordingState) async {
        let source = sources[index]
        if !state.paused { confirmedPaused.remove(index) }
        guard !isSetAside(index) else {
            sendAside(state, to: index)
            return
        }
        let order = nextChange()
        let answer = await answer(from: index, .change) {
            await source.apply(state, order: order)
        }
        if state.paused, answer != nil { confirmedPaused.insert(index) }
    }

    static let screenSources: Set<String> = ["Screen text", "Visual record"]

    public func restartScreen(_ whileStopped: @escaping @Sendable () -> Void) async -> Bool {
        await inOrder { await self.restartScreenNow(whileStopped) }
    }

    private var screen: [Int] {
        sources.indices.filter { Self.screenSources.contains(sources[$0].name) }
    }

    private func restartScreenNow(_ whileStopped: @escaping @Sendable () -> Void) async -> Bool {
        screenHolds.append(whileStopped)
        guard started, let control = startedControl else {
            releaseStoppedScreen()
            return screenHolds.isEmpty
        }
        return await finishScreenRestart(control)
    }

    private func releaseStoppedScreen() {
        guard !screen.contains(where: isSetAside) else { return }
        let holds = screenHolds
        screenHolds = []
        holds.forEach { $0() }
    }

    private func finishScreenRestart(_ control: RecordingControl) async -> Bool {
        let screen = screen
        guard !screen.contains(where: isSetAside) else { return false }
        for index in screen {
            var held = currentState(control)
            held.screenAway = true
            await applyOne(index, held)
        }
        guard !screen.contains(where: isSetAside) else { return false }
        releaseStoppedScreen()
        for index in screen { await applyOne(index, currentState(control)) }
        return !screen.contains(where: isSetAside)
    }

    public static func startRetryDelay(afterFailures failures: Int) -> TimeInterval {
        let doublings = Double(max(0, min(failures - 1, 10)))
        return min(longestStartRetry, firstStartRetry * pow(2, doublings))
    }

    private func startWorked(_ index: Int) {
        startRetries.removeValue(forKey: index)?.timer?.cancel()
        failures[sources[index].name] = nil
    }

    private func startFailed(_ index: Int, because error: any Error) {
        failures[sources[index].name] = "\(error)"
        startRetries[index]?.timer?.cancel()
        let count = (startRetries[index]?.failures ?? 0) + 1
        let delay = Self.startRetryDelay(afterFailures: count)
        let run = startRun
        let timer = Task { [weak self, startRetryWait] in
            do { try await startRetryWait(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.startRetryDue(index, run: run)
        }
        startRetries[index] = StartRetry(run: run, failures: count, delay: delay, timer: timer)
    }

    private var startRun: Int { startRuns.withLock { $0 } }

    public nonisolated func endStartRetries() {
        startRuns.withLock { $0 += 1 }
    }

    private func dropStartRetries() {
        endStartRetries()
        for retry in startRetries.values { retry.timer?.cancel() }
        startRetries = [:]
    }

    private func holdStartRetry(_ index: Int) {
        guard startRetries[index]?.delay != nil else { return }
        defer { changeHandler?() }
        startRetries[index]?.timer?.cancel()
        startRetries[index]?.timer = nil
        startRetries[index]?.delay = nil
    }

    private func startRetryDue(_ index: Int, run: Int) async {
        await inOrder { await self.startAgain(index, run: run) }
    }

    private func startAgain(_ index: Int, run: Int) async {
        guard !isSetAside(index) else {
            holdStartRetry(index)
            return
        }
        guard run == startRun, started, startRetries[index] != nil,
            let control = startedControl
        else { return }
        defer { changeHandler?() }
        let source = sources[index]
        var held = currentState(control)
        guard await mayStart(index, held) else {
            holdStartRetry(index)
            return
        }
        held.paused = true
        let waiting = held
        let order = nextChange()
        let answer = await answer(from: index, .start) {
            await source.apply(waiting, order: order)
            guard await self.startRun == run else { throw CancellationError() }
            try await source.start()
        }
        guard run == startRun else { return }
        switch answer {
        case .success: startWorked(index)
        case .failure(let error):
            startFailed(index, because: error)
            confirmedPaused.insert(index)
            return
        case nil: return
        }
        let state = currentState(control)
        guard await mayStart(index, state), run == startRun else { return }
        await applyOne(index, currentState(control))
    }

    private func mayStart(_ index: Int, _ state: RecordingState) async -> Bool {
        guard !isSetAside(index) else { return false }
        let source = sources[index]
        let answer = await answer(from: index, .ask) { await source.mayStartAgain(state) }
        return (try? answer?.get()) ?? false
    }

    private func followStartRetries(_ state: RecordingState) async {
        for index in startRetries.keys.sorted() where !isSetAside(index) {
            if await !mayStart(index, state) {
                holdStartRetry(index)
            } else if let retry = startRetries[index], retry.delay == nil {
                await startAgain(index, run: retry.run)
            }
        }
    }

    private func currentState(_ control: RecordingControl) -> RecordingState {
        let state = control.currentOrPaused()
        observation?.recheckIfDifferent(from: state)
        return state
    }

    func follow(_ control: RecordingControl) async {
        await inOrder {
            let state = await self.currentState(control)
            guard await !self.followsWhileStopped else {
                await self.followStopped(state)
                return
            }
            await self.applySaved(control)
            await self.discardIfAsked(state)
            await self.followStartRetries(state)
            await self.reportIfAnySetAside()
        }
    }

    private func reportIfAnySetAside() {
        if !notAnswering.isEmpty { changeHandler?() }
    }

    private func discardIfAsked(_ state: RecordingState) async {
        guard let request = state.discardBuffersRequestedAt, request != handledDiscardRequest
        else { return }
        handledDiscardRequest = request
        onDiscard(await discardNow() ? request : nil)
    }

    @discardableResult
    public func discardBuffered() async -> Bool {
        await inOrder { await self.discardNow() }
    }

    private func discardNow() async -> Bool {
        dropRetry()
        var isConfirmed = true
        for (index, source) in sources.enumerated() {
            guard isSetAside(index) else {
                if await answer(from: index, .ask, { await source.discardBuffered() }) == nil {
                    isConfirmed = false
                }
                continue
            }
            let discarding = Task { await source.discardBuffered() }
            guard !stillStopping.contains(index) else {
                isConfirmed = false
                continue
            }
            let inTime = await StopDeadline.finishes(
                discarding,
                within: Self.setAsideDiscardTimeout,
                wait: answerWait
            )
            if !inTime { isConfirmed = false }
        }
        return isConfirmed
    }

    public func saveBuffered(
        capturedIn ranges: [ClosedRange<Date>],
        isWanted: @escaping @Sendable () async -> Bool = { true }
    ) async {
        let asks = [(ranges: ranges, isWanted: isWanted)]
        guard let later = await saveInOrder(asks) else { return }
        await retryLater(later, isWanted: isWanted).value
    }

    private func saveInOrder(
        _ asks: [(ranges: [ClosedRange<Date>], isWanted: @Sendable () async -> Bool)]
    ) async -> EarlySaveRetry? {
        let began = await inOrder { () -> EarlySaveAnswers in
            var wanted: [ClosedRange<Date>] = []
            for ask in asks {
                if await ask.isWanted() { wanted += ask.ranges }
            }
            guard !wanted.isEmpty else { return EarlySaveAnswers() }
            return await self.beginSaves(wanted)
        }
        for save in began.saves {
            await save.value
        }
        guard began.drops == retryDrops else { return nil }
        return began.retry
    }

    private func retryLater(
        _ later: EarlySaveRetry,
        isWanted: @escaping @Sendable () async -> Bool
    ) -> Task<Void, Never> {
        if var pending = retry {
            pending.asks.append((later.ranges, isWanted))
            retry = pending
            return pending.task
        }
        let task = Task { await self.fireRetry() }
        retry = Retry(at: later.at, asks: [(later.ranges, isWanted)], task: task)
        return task
    }

    private func dropRetry() {
        retryDrops += 1
        retry?.task.cancel()
        retry = nil
    }

    private func fireRetry() async {
        guard let first = retry else { return }
        var at = first.at
        for attempt in 0..<2 {
            await wait(until: at)
            guard let due = retry, due.task == first.task else { return }
            retry = nil
            let drops = retryDrops
            guard let later = await saveInOrder(due.asks), attempt == 0, later.at > at,
                retry == nil, retryDrops == drops
            else { return }
            retry = Retry(at: later.at, asks: due.asks, task: first.task)
            at = later.at
        }
    }

    private func wait(until at: Date) async {
        for _ in 0..<2 {
            let delay = at.timeIntervalSince(now())
            guard delay > 0, !Task.isCancelled else { return }
            await retryWait(min(delay, Self.longestRetryWait))
        }
    }

    private struct EarlySaveAnswers {
        var saves: [Task<Void, Never>] = []
        var retry: EarlySaveRetry?
        var drops = 0
    }

    private func beginSaves(_ ranges: [ClosedRange<Date>]) async -> EarlySaveAnswers {
        guard started, let control = startedControl else { return EarlySaveAnswers() }
        let state = currentState(control)
        guard !state.paused, state.discardBuffersRequestedAt == handledDiscardRequest else {
            return EarlySaveAnswers()
        }
        var answers = EarlySaveAnswers(drops: retryDrops)
        for (index, source) in sources.enumerated() where !isSetAside(index) {
            let asked = await answer(from: index, .ask) {
                await source.askToSaveBuffered(capturedIn: ranges)
            }
            guard let answer = try? asked?.get() else { continue }
            if let save = answer.save { answers.saves.append(save) }
            guard let later = answer.retry else { continue }
            let at = max(answers.retry?.at ?? later.at, later.at)
            answers.retry = EarlySaveRetry(
                at: at,
                ranges: (answers.retry?.ranges ?? []) + later.ranges
            )
        }
        return answers
    }

    @discardableResult
    public func saveSpeechAtNextPause(
        heardBy cutoff: Date,
        isWanted: @escaping @Sendable () async -> Bool = { true }
    ) async -> Bool {
        await inOrder { () -> Bool in
            guard await isWanted() else { return false }
            return await self.askForSpeech(heardBy: cutoff)
        }
    }

    private func askForSpeech(heardBy cutoff: Date) async -> Bool {
        guard started, let control = startedControl else { return false }
        let state = currentState(control)
        guard !state.paused, state.discardBuffersRequestedAt == handledDiscardRequest else {
            return false
        }
        var taken = false
        for (index, source) in sources.enumerated() where !isSetAside(index) {
            let asked = await answer(from: index, .ask) {
                await source.saveSpeechAtNextPause(heardBy: cutoff)
            }
            if (try? asked?.get()) == true { taken = true }
        }
        return taken
    }

    public func apply(_ state: RecordingState) async {
        await inOrder { await self.applyNow(state) }
    }

    private func applySaved(_ control: RecordingControl) async {
        for index in sources.indices {
            await applyOne(index, currentState(control))
        }
    }

    private func applyNow(_ state: RecordingState) async {
        for index in sources.indices {
            var latest = state
            if !state.paused, let control = startedControl {
                let saved = currentState(control)
                if saved.paused { latest = saved }
            }
            await applyOne(index, latest)
        }
    }

    @discardableResult
    private func inOrder<Value: Sendable>(
        _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        let previous = lastWork
        let current = Task {
            await previous?.value
            return await work()
        }
        lastWork = Task { _ = await current.value }
        return await current.value
    }

    public func stop() async {
        dropStartRetries()
        await inOrder { await self.stopNow() }
    }

    package func stopButFollowRequests() async {
        dropStartRetries()
        await inOrder {
            await self.stopNow(keepsWatching: true)
            await self.followWhileStopped()
        }
    }

    private func stopNow(keepsWatching: Bool = false) async {
        dropRetry()
        dropStartRetries()
        if !keepsWatching {
            observation?.cancel()
            observation = nil
        }
        started = false
        for index in sources.indices.reversed() where !stillStopping.contains(index) {
            let source = sources[index]
            let stopping = Task { await source.stop() }
            let inTime = await StopDeadline.finishes(
                stopping,
                within: Self.stopTimeout,
                wait: stopWait
            )
            notAnswering[index] = nil
            let unfinished = pending.removeValue(forKey: index)
            guard !inTime || unfinished != nil else { continue }
            stillStopping.insert(index)
            lateStops[index] = Task {
                await stopping.value
                if let unfinished {
                    _ = await unfinished.value
                    await source.stop()
                }
                await self.stopFinishedLate(index)
            }
        }
        releaseStoppedScreen()
    }

    private func stopFinishedLate(_ index: Int) async {
        await inOrder { await self.rejoin(index) }
    }

    private func rejoin(_ index: Int) async {
        stillStopping.remove(index)
        lateStops[index] = nil
        if screen.contains(index) { releaseStoppedScreen() }
        if started, let control = startedControl {
            await startOne(index, control: control)
        }
        changeHandler?()
    }

    public func statusLines() async -> [String] {
        var lines: [String] = []
        for source in reporters {
            let line = await line(of: source, withDetails: true)
            lines.append(line.text)
            lines += line.details.map { "  " + $0 }
        }
        return lines
    }

    private func read(
        _ source: any StatusSource,
        withDetails: Bool
    ) async -> (text: String, details: [String])? {
        let id = ObjectIdentifier(source)
        guard unread[id] == nil else { return silent.contains(id) ? nil : lastRead[id] }
        let reading = Task {
            (await source.statusLine(), withDetails ? await source.statusDetails() : [])
        }
        let inTime = await StopDeadline.finishes(
            Task { _ = await reading.value },
            within: Self.statusTimeout,
            wait: answerWait
        )
        guard !inTime else {
            let answer = await reading.value
            lastRead[id] = answer
            return answer
        }
        if unread[id] == nil {
            let read = UUID()
            unread[id] = read
            Task {
                _ = await reading.value
                self.readable(id, read)
            }
            Task { [answerWait] in
                try? await answerWait(Self.answerTimeout)
                self.stillUnread(id, read)
            }
        }
        return silent.contains(id) ? nil : lastRead[id]
    }

    private func readable(_ id: ObjectIdentifier, _ read: UUID) {
        guard unread[id] == read else { return }
        unread[id] = nil
        guard silent.remove(id) != nil else { return }
        changeHandler?()
    }

    private func stillUnread(_ id: ObjectIdentifier, _ read: UUID) {
        guard unread[id] == read else { return }
        silent.insert(id)
        changeHandler?()
    }

    private func line(
        of source: any StatusSource,
        withDetails: Bool = false
    ) async -> (text: String, details: [String]) {
        let index = sources.firstIndex { $0 === source }
        if let index, stillStopping.contains(index) {
            return (
                "\(source.name): stop still running after \(Int(Self.stopTimeout)) s", []
            )
        }
        if let index, notAnswering[index] != nil {
            return (
                "\(source.name): not answering after \(Int(Self.answerTimeout)) s", []
            )
        }
        if let failure = failures[source.name] {
            let next = index.flatMap { startRetries[$0] }.map { retry in
                retry.delay.map { ", trying again in \(Int($0.rounded(.up))) s" }
                    ?? ", trying again when recording resumes"
            }
            return ("\(source.name): failed to start: \(failure)\(next ?? "")", [])
        }
        guard let read = await read(source, withDetails: withDetails) else {
            let text = silent.contains(ObjectIdentifier(source)) ? "not answering" : "starting"
            return ("\(source.name): \(text)", [])
        }
        return ("\(source.name): \(read.text)", read.details)
    }
}
