import AppKit
import Foundation
import RecallCore

final class SystemAudioInput: AudioInput, @unchecked Sendable {
    let meeting: MeetingAudioPermission
    var captureGeneration = 0
    let lock = NSLock()
    let audioEpoch: @Sendable () -> Int?
    var streamEpoch = 0
    let savedControl: @Sendable () -> RecordingState
    private var manualEpoch: Int?
    var sessionAway: @Sendable () -> Bool = { true }
    var endingSession: Int?
    var heldAtEnd: TimeInterval?
    let source: any SystemAudioSource
    let silencedApps: SilencedApps
    let silencedAppsInBrowserCall: SilencedInBrowserCall?
    let runningApps: @Sendable () -> [ListedApp]
    let now: @Sendable () -> ContinuousClock.Instant
    let refreshInterval: Duration?
    let windowEvents: (any WindowEventWatch)?
    let deadline: SurveyDeadline
    let sourceDeadline: SurveyDeadline
    let filterDeadline: SurveyDeadline
    let outputWatch: (any AudioOutputWatch)?
    let ledger: AudioHoldLedger
    let reportsSurveyCounts: Bool
    private var surveyCounts: AudioSurveyCounts?
    var silencedBy = AudioDrop.silenced
    var history = OutputHistory()
    var guards: [PlaybackSilence] = []
    var formerGuards: [PlaybackSilence: ContinuousClock.Instant] = [:]
    var silencedForPlayback = false
    var forcedMute = false
    var windowEventTimes: [ContinuousClock.Instant] = []
    var unclearSession: Int?
    var refusedSession: Int?
    var onSamples: (@Sendable (AudioSamples) -> Void)?
    var onStop: (@Sendable (String) -> Void)?
    var filter: SystemAudioFilter?
    var appliedFilter: SystemAudioFilter?
    var lastAudibleFilter = SystemAudioFilter.hearingNothing
    var filterTask: Task<Void, Never>?
    var updateCall: FilterUpdateCall?
    var updatesBegun = 0
    var updateInFlight: Bool { updateCall != nil }
    var needsFilterSurvey = false
    var edge = ResumeEdge()
    private let uptime: @Sendable () -> SuspendingClock.Instant
    var blockedRestart: Task<Void, Never>?
    let waitForBlockedUpdate: @Sendable () async -> Void
    static let blockedUpdate = "system audio filter update blocked"
    var failedUpdates = 0
    var surveyCalls = OverdueCalls()
    var surveyWaiter: AsyncStream<Void>.Continuation?
    var sourceCalls = OverdueCalls()
    var sourceStarted = false
    var stuck = StuckCaptureWatch()
    var spare: SpareCapture?
    var spareTask: Task<Void, Never>?
    var sparesOpened = 0
    var liveCapture = 0
    var liveFrom: ContinuousClock.Instant?
    let listenDeadline: SurveyDeadline
    private var requestedAt: ContinuousClock.Instant?
    var held = HeldSystemAudio()
    var session = 0
    var surveying = false
    var surveyAgain = false
    var refreshTask: Task<Void, Never>?
    var launchObserver: NSObjectProtocol?
    var note: String?
    var noteDetails: [String] = []
    var loggedSurvey: String?
    let logSurvey: @Sendable (String) -> Void
    let logStop: @Sendable (String) -> Void
    let ownApp: ListedApp?
    let previews: PreviewAudioGate
    var selfExcludedSince: ContinuousClock.Instant? {
        didSet { previews.systemLeavesOutRecall(from: selfExcludedSince) }
    }

    init(
        silencedApps: @escaping SilencedApps,
        silencedAppsInBrowserCall: SilencedInBrowserCall? = nil,
        source: any SystemAudioSource = ScreenCaptureAudioSource(),
        audioEpoch: @escaping @Sendable () -> Int? = { 0 },
        savedControl: @escaping @Sendable () -> RecordingState = { RecordingState(callMode: true) },
        windowEvents: (any WindowEventWatch)? = nil,
        runningApps: @escaping @Sendable () -> [ListedApp] = {
            NSWorkspace.shared.runningApplications.compactMap { app in
                app.bundleIdentifier.map {
                    ListedApp(processID: app.processIdentifier, bundleID: $0)
                }
            }
        },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        uptime: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
        refreshInterval: Duration? = .seconds(2),
        deadline: SurveyDeadline = SurveyDeadline(),
        sourceDeadline: SurveyDeadline = SurveyDeadline(timeout: .seconds(10)),
        filterDeadline: SurveyDeadline = SurveyDeadline(timeout: .seconds(10)),
        listenDeadline: SurveyDeadline = SurveyDeadline(timeout: .seconds(5)),
        waitForBlockedUpdate: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(2))
        },
        outputWatch: (any AudioOutputWatch)? = nil,
        ledger: AudioHoldLedger = AudioHoldLedger(),
        reportsSurveyCounts: Bool = false,
        logSurvey: @escaping @Sendable (String) -> Void = {
            AudioLog.logger.log("\($0, privacy: .public)")
        },
        logStop: @escaping @Sendable (String) -> Void = {
            AudioLog.logger.error("\($0, privacy: .public)")
        },
        ownApp: ListedApp? = .playerHost,
        previews: PreviewAudioGate = .shared
    ) {
        meeting = MeetingAudioPermission(now: now)
        self.logSurvey = logSurvey
        self.logStop = logStop
        self.ownApp = ownApp
        self.previews = previews
        self.silencedApps = silencedApps
        self.silencedAppsInBrowserCall = silencedAppsInBrowserCall
        self.audioEpoch = audioEpoch
        self.savedControl = savedControl
        manualEpoch = audioEpoch()
        self.source = source
        self.runningApps = runningApps
        self.now = now
        self.uptime = uptime
        self.refreshInterval = refreshInterval
        self.windowEvents = windowEvents
        self.deadline = deadline
        self.sourceDeadline = sourceDeadline
        self.filterDeadline = filterDeadline
        self.listenDeadline = listenDeadline
        self.waitForBlockedUpdate = waitForBlockedUpdate
        self.outputWatch = outputWatch
        self.ledger = ledger
        self.reportsSurveyCounts = reportsSurveyCounts
    }

    func countSurvey(session current: Int, _ update: (inout AudioSurveyCounts) -> Void) {
        guard reportsSurveyCounts else { return }
        lock.withLock {
            guard session == current, var counts = surveyCounts else { return }
            update(&counts)
            surveyCounts = counts
        }
    }

    func statusNote() -> String? {
        lock.withLock {
            guard blockedRestart == nil else { return "silenced: \(Self.blockedUpdate)" }
            guard filter != nil, stuck.isSuspect else { return note }
            return [note, Self.onlySilence].compactMap { $0 }.joined(separator: "; ")
        }
    }

    func statusDetails() -> [String] {
        lock.withLock {
            let tally = ledger.snapshot
            guard filter != nil || tally.received > 0 else { return noteDetails }
            let waiting = held.heldSeconds
            let hold = tally.summary(held: waiting, silenced: ledger.silencedSeconds)
            let surveys = ledger.surveys.snapshot.summary.map { ["system audio surveys: " + $0] }
            var details = noteDetails
            if !formerGuards.isEmpty {
                details.append(
                    "Recent window privacy check. Some system audio may still be omitted."
                )
            }
            details += ["system audio hold: " + hold] + (surveys ?? [])
            if filter != nil, let surveyCounts { details.append(surveyCounts.line) }
            if reportsSurveyCounts, filter != nil {
                details.append(tally.sampleBalance(held: waiting))
            }
            if let requestedAt, let delivery = source.delivery, delivery.session == session {
                details.append(delivery.line(requestedAt: requestedAt, now: now()))
            }
            return details
        }
    }

    func savingNothing() -> String? {
        lock.withLock {
            guard filter != nil else { return nil }
            guard !needsFilterSurvey else { return "waiting for a safe filter" }
            return ledger.savingNothing() ?? (isMissingSound ? Self.soundMissing : nil)
        }
    }

    var bufferedGeneration: Int { meeting.generation }

    func beginBuffering(generation: Int) {
        meeting.beginBuffering(generation: generation)
    }

    func endBuffering(generation: Int) {
        meeting.endBuffering(generation: generation)
    }

    func savePermission(generation: Int) -> AudioSavePermission {
        let automatic = !meeting.isManual
        return AudioSavePermission(automatic: automatic) { [self] in
            let paused =
                automatic ? savedControl().paused : manualState(generation: generation).paused
            if paused { return false }
            return allowsBufferedAudio(generation: generation)
        }
    }

    private func manualState(generation: Int) -> RecordingState {
        let state = savedControl()
        if state.paused { meeting.discardManualBuffer(generation: generation) }
        return state
    }

    func allowsBufferedAudio(generation: Int) -> Bool {
        allowsMeetingAudio(generation: generation) || meeting.allowsManualTail(generation)
    }

    func allowsMeetingAudio(
        generation: Int,
        checkingManualPermission: Bool = false,
        ending: Bool = false
    ) -> Bool {
        guard meeting.allows(generation, ending: ending) else { return false }
        if meeting.isManual {
            return (!checkingManualPermission || source.permission() == .granted)
                && meeting.allows(generation)
        }
        guard source.permission() == .granted else {
            endCall(generation, because: .noPermission)
            return false
        }
        guard let app = meeting.app(for: generation) else {
            endCall(generation, because: .notConfirmed)
            return false
        }
        if let problem = CallStop.inRunningList(app, runningApps()) {
            endCall(generation, because: problem)
            return false
        }
        return meeting.allows(generation, ending: ending)
    }

    func endCall(
        _ generation: Int,
        because reason: CallStop,
        found: [String] = [],
        isBlockedSite: Bool = false
    ) {
        let reason = meeting.app(for: generation) == nil ? .notConfirmed : reason
        guard meeting.end(generation: generation, isBlockedSite: isBlockedSite) else { return }
        let more = found.count > 8 ? ["\(found.count - 8) more"] : []
        logSurvey(
            (["call sound stopped: \(reason.rawValue)"] + found.prefix(8) + more)
                .joined(separator: "; ")
        )
    }

    func applyManualMode(_ enabled: Bool) {
        let epoch = enabled ? audioEpoch() : nil
        lock.withLock { manualEpoch = epoch }
    }

    func inspectionGeneration(session current: Int) -> Int? {
        let (generation, epoch, away, ending) = lock.withLock {
            (
                session == current ? captureGeneration : nil, streamEpoch, sessionAway,
                endingSession == current
            )
        }
        guard let generation, !Task.isCancelled, !away(), audioEpoch() == epoch,
            meeting.allows(generation, ending: ending)
        else { return nil }
        if meeting.isManual {
            guard lock.withLock({ manualEpoch == epoch }),
                manualState(generation: generation).recordsSystemAudio
            else { return nil }
        }
        guard
            allowsMeetingAudio(
                generation: generation,
                checkingManualPermission: true,
                ending: ending
            ),
            !Task.isCancelled, !away(), audioEpoch() == epoch,
            lock.withLock({
                session == current && (!sourceStarted || filter != nil)
                    && (!meeting.isManual || manualEpoch == epoch)
            }), meeting.allows(generation, ending: ending)
        else { return nil }
        return generation
    }

    func permission() -> AudioPermission {
        source.permission()
    }

    func start(
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        try await start(generation: meeting.generation, onSamples: onSamples, onStop: onStop)
    }

    func start(
        generation: Int,
        isAway: @escaping @Sendable () -> Bool = { false },
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        guard let epoch = audioEpoch(), !isAway(), meeting.allows(generation) else {
            throw CancellationError()
        }
        if meeting.isManual {
            guard lock.withLock({ manualEpoch == epoch }),
                manualState(generation: generation).recordsSystemAudio
            else {
                throw CancellationError()
            }
        } else if savedControl().paused
            || lock.withLock({ captureGeneration == generation && streamEpoch != epoch })
        {
            endCall(generation, because: .paused)
            throw CancellationError()
        }
        let requested = source.delivery.map { _ in now() }
        guard let current = await resetSession() else { throw CancellationError() }
        try lock.withLock {
            guard session == current else { throw CancellationError() }
            guard !sourceCalls.anyOverdue else { throw SystemAudioNotResponding() }
            captureGeneration = generation
            streamEpoch = epoch
            sessionAway = isAway
        }
        guard inspectionGeneration(session: current) == generation else {
            throw CancellationError()
        }
        startWatchingOutput(session: current)
        let surveyedAt = now()
        let filter: SystemAudioFilter
        let note: SurveyNote
        switch await surveyedFilter(surveyedAt: surveyedAt, session: current) {
        case .success(let found): (filter, note) = found
        case .failure(let error):
            if lock.withLock({ session == current }) {
                if error is CancellationError, meeting.isEnding {
                    meeting.end(generation: generation)
                } else if !(error is SurveyStillRunning),
                    error is CancellationError || !meeting.includesPrivateWindows(generation)
                {
                    endCall(
                        generation,
                        because: error is CancellationError ? .paused : .checkFailed
                    )
                }
                outputWatch?.stop()
            }
            throw error
        }
        let effective = lock.withLock { () -> SystemAudioFilter? in
            guard current == session, meeting.allows(generation) else { return nil }
            self.note = note.text
            noteDetails = note.details
            formerGuards = [:]
            replaceGuards(with: note.guards, at: surveyedAt)
            forcedMute = note.forcedMute
            silencedForPlayback = note.forPlayback
            silencedBy = note.forPlayback ? .surveyLoud : .silenced
            ledger.restart()
            requestedAt = requested
            self.onSamples = { [audioEpoch] piece in
                guard !isAway(), audioEpoch() == epoch else { return }
                onSamples(piece)
            }
            self.onStop = onStop
            self.filter = filter
            held = HeldSystemAudio(keptFrom: note.unclearUntil ?? surveyedAt)
            edge = ResumeEdge(openedAt: uptime())
            windowEventTimes = []
            unclearSession = nil
            refusedSession = nil
            silenceIfUnsafe()
            markSilence()
            return self.filter ?? filter
        }
        guard let effective else {
            if lock.withLock({ session == current }) { outputWatch?.stop() }
            throw CancellationError()
        }
        remember(note, session: current)
        if isAway() {
            lock.withLock { if session == current { edge.away() } }
        }
        let samples: @Sendable (AudioSamples) -> Void = { [weak self] in
            guard let self else { return }
            guard self.audioEpoch() == epoch else {
                self.reportStop(
                    "system audio interrupted",
                    session: current,
                    discardHeld: true,
                    because: .paused
                )
                return
            }
            self.received($0, session: current, away: isAway(), capture: 0)
        }
        let stopped: @Sendable (String) -> Void = { [weak self] in
            self?.captureStopped($0, capture: 0, session: current)
        }
        let authorized: @Sendable () -> Bool = { [weak self] in
            guard let self, !self.endsForSavedPause(generation: generation),
                self.inspectionGeneration(session: current) == generation
            else { return false }
            return self.lock.withLock { self.session == current && self.filter != nil }
        }
        let started = await withinSourceDeadline { [source] in
            guard authorized() else { throw CancellationError() }
            try await source.start(
                session: current,
                filter: effective,
                authorized: authorized,
                onSamples: samples,
                onStop: stopped
            )
        }
        switch started {
        case .finished: break
        case .failed(let error):
            let active = lock.withLock {
                guard session == current else { return false }
                self.onSamples = nil
                self.onStop = nil
                self.filter = nil
                markSilence()
                return true
            }
            if active { outputWatch?.stop() }
            throw error
        case .timedOut:
            abandonStart(session: current)
            throw SystemAudioNotResponding()
        }
        guard authorized() else {
            _ = await resetSession(matching: current)
            throw CancellationError()
        }
        let ownLeftOut = leavesOutOwnApp(session: current)
        let active = lock.withLock {
            guard session == current else { return false }
            sourceStarted = true
            sourceCalls.answered()
            appliedFilter = effective
            lastAudibleFilter = effective
            selfExcludedSince = ownLeftOut ? surveyedAt : nil
            _ = scheduleFilterUpdate()
            return true
        }
        guard active else { return }
        Self.log(effective)
        windowEvents?.start { [weak self] in self?.windowChanged(session: current) }
        startRefreshing(session: current)
    }

    private func endsForSavedPause(generation: Int) -> Bool {
        guard !meeting.isManual, savedControl().paused else { return false }
        endCall(generation, because: .paused)
        return true
    }

    func stop() async {
        _ = await resetSession()
    }

    func resetSession(matching expected: Int? = nil) async -> Int? {
        guard let (current, stalled, spare) = endSession(matching: expected) else { return nil }
        async let spareClosed: Void = waitForSpare(spare)
        if !stalled {
            let outcome = await withinSourceDeadline { [source] in
                await source.stop(session: current)
            }
            if case .timedOut = outcome {
                logStop("gave up waiting for the system audio stream to stop")
            }
        }
        await spareClosed
        return current
    }

    private func endSession(
        matching expected: Int?
    ) -> (session: Int, stalled: Bool, spare: Task<Void, Never>?)? {
        typealias Retired = (Int, Task<Void, Never>?, NSObjectProtocol?, Task<Void, Never>?, Bool)
        var closingSpare: Task<Void, Never>?
        let retired = lock.withLock { () -> Retired? in
            guard expected == nil || session == expected else { return nil }
            session += 1
            closingSpare = endSpareWithSession()
            _ = sourceCalls.giveUp(at: now())
            if reportsSurveyCounts { surveyCounts = AudioSurveyCounts() }
            defer {
                sessionAway = { true }
                onSamples = nil
                onStop = nil
                filter = nil
                appliedFilter = nil
                selfExcludedSince = nil
                sourceStarted = false
                edge = ResumeEdge()
                filterTask = nil
                needsFilterSurvey = false
                blockedRestart?.cancel()
                blockedRestart = nil
                failedUpdates = 0
                surveyWaiter?.finish()
                surveyWaiter = nil
                surveying = false
                surveyAgain = false
                markSilence()
                ledger.dropped(.stopped, held.dropAll())
                refreshTask = nil
                launchObserver = nil
                guards = []
                formerGuards = [:]
                forcedMute = false
                silencedForPlayback = false
            }
            return (session, refreshTask, launchObserver, filterTask, sourceCalls.anyOverdue)
        }
        guard let (current, refresh, observer, update, stalled) = retired else { return nil }
        update?.cancel()
        refresh?.cancel()
        windowEvents?.stop()
        outputWatch?.stop()
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        return (current, stalled, closingSpare)
    }

    private func abandonStart(session current: Int) {
        guard let next = endSession(matching: current)?.session else { return }
        let call = lock.withLock { sourceCalls.beginOverdue(at: now()) }
        Task { [weak self, source] in
            await source.stop(session: next)
            self?.sourceCallEnded(call)
        }
        AudioLog.logger.error("system audio did not start in time")
    }

    private func withinSourceDeadline(
        _ work: @escaping @Sendable () async throws -> Void
    ) async -> SurveyOutcome<Void> {
        let call = lock.withLock {
            let next = sourceCalls.next()
            sourceCalls.begin(next)
            return next
        }
        let outcome = await sourceDeadline.run { [weak self] in
            defer { self?.sourceCallEnded(call) }
            try await work()
        }
        if case .timedOut = outcome {
            lock.withLock { sourceCalls.passDeadline(call, at: now()) }
        }
        return outcome
    }

    func interrupted(session current: Int) {
        lock.withLock {
            guard session == current else { return }
            surveyCalls.interrupted()
            sourceCalls.interrupted()
        }
    }

    private func sourceCallEnded(_ call: Int) {
        lock.withLock { _ = sourceCalls.end(call) }
    }

    func reportStop(
        _ reason: String,
        session current: Int,
        onlyIfBlocked: Bool = false,
        discardHeld: Bool = false,
        because cause: CallStop
    ) {
        let report = lock.withLock { () -> (@Sendable (String) -> Void)? in
            guard session == current, filter != nil else { return nil }
            guard !onlyIfBlocked || blockedRestart != nil else { return nil }
            if discardHeld || !meeting.isManual || needsFilterSurvey || filterTask != nil {
                blockedRestart?.cancel()
                blockedRestart = nil
                endCall(captureGeneration, because: cause)
                ledger.dropped(.stopped, held.dropAll())
                filter = nil
                refreshTask?.cancel()
            }
            return onStop
        }
        report?(reason)
    }

    func discardHeld() {
        lock.withLock {
            spare?.end()
            stuck.pause()
            ledger.dropped(.away, held.dropAll())
            edge.away()
        }
    }

    var isStillClosing: Bool {
        lock.withLock { filter == nil && (sourceCalls.anyOverdue || spare != nil) }
    }

    func startedLate(generation: Int) -> Bool { meeting.startedLate(generation) }

    func missed(_ samples: ArraySlice<Float>) {
        lock.withLock { held.miss(samples) }
    }

    var heldSeconds: TimeInterval {
        lock.withLock { held.heldSeconds }
    }

    private func windowChanged(session current: Int) {
        let surveys = lock.withLock {
            guard current == session else { return false }
            windowEventTimes.append(now())
            return refreshInterval != nil
        }
        if surveys {
            Task { await refreshFilter(session: current) }
        }
    }

    func received(_ piece: AudioSamples, session current: Int, away: Bool, capture: Int) {
        var denied = false
        lock.withLock {
            guard current == session, capture == liveCapture, let filter else { return }
            guard allowsMeetingAudio(generation: captureGeneration) else {
                denied = true
                return
            }
            ledger.received(piece.seconds)
            if away {
                stuck.pause()
                spare?.end()
                edge.away()
                held.miss(piece.samples[...])
                ledger.dropped(.away, held.dropAll() + piece.seconds)
                return
            }
            guard edge.allows(piece, at: now(), uptime: uptime()) else {
                if sourceStarted { held.miss(piece.samples[...]) }
                ledger.dropped(.away, piece.seconds)
                return
            }
            guard !surveyCalls.anyOverdue else {
                held.miss(piece.samples[...])
                ledger.dropped(.surveyFailed, piece.seconds)
                return
            }
            guard filter != .hearingNothing else {
                stuck.pause()
                held.miss(piece.samples[...])
                ledger.dropped(silencedBy, piece.seconds)
                return
            }
            guard filterTask == nil, appliedFilter == filter else {
                stuck.pause()
                if sourceStarted { held.miss(piece.samples[...]) }
                ledger.dropped(.settling, piece.seconds)
                return
            }
            if let liveFrom, piece.heardAt < liveFrom {
                ledger.dropped(.settling, piece.seconds)
                return
            }
            liveFrom = nil
            stuck.heard(piece)
            if !stuck.isSuspect { spare?.end() }
            var piece = piece
            piece.leavesOutRecall = selfExcludedSince.map { piece.heardAt >= $0 } ?? false
            ledger.dropped(held.hold(piece))
        }
        if denied {
            reportStop("meeting permission unavailable", session: current, because: .notConfirmed)
        }
    }

    func leavesOutOwnApp(session current: Int) -> Bool {
        guard let ownApp else { return false }
        return source.leavesOut(ownApp, session: current)
    }
}

struct SystemAudioNotResponding: Error, CustomStringConvertible {
    var description: String { "system audio capture did not respond" }
}

struct FilterUpdateCall {
    static let patience: Duration = .seconds(45)

    let id: Int
    let session: Int
    let began: ContinuousClock.Instant
}

struct OverdueCalls {
    static let firstPatience: Duration = .seconds(20)
    static let patienceAfterInterruption: Duration = .seconds(5)
    static let longestPatience: Duration = .seconds(120)

    private var last = 0
    private var running: Set<Int> = []
    private var overdue: [Int: ContinuousClock.Instant] = [:]
    private var patience = Self.firstPatience

    var anyOverdue: Bool { !overdue.isEmpty }

    mutating func next() -> Int {
        last += 1
        return last
    }

    mutating func begin(_ call: Int) {
        running.insert(call)
    }

    mutating func beginIfIdle(_ call: Int) -> Bool {
        guard running.isEmpty else { return false }
        begin(call)
        return true
    }

    mutating func beginOverdue(at now: ContinuousClock.Instant) -> Int {
        let call = next()
        running.insert(call)
        overdue[call] = now
        return call
    }

    mutating func passDeadline(_ call: Int, at now: ContinuousClock.Instant) {
        if running.contains(call) { overdue[call] = now }
    }

    mutating func end(_ call: Int) -> Bool {
        running.remove(call)
        return overdue.removeValue(forKey: call) != nil && overdue.isEmpty
    }

    mutating func giveUp(at now: ContinuousClock.Instant) -> Bool {
        guard let oldest = overdue.values.min(), now - oldest >= patience else { return false }
        running.subtract(overdue.keys)
        overdue.removeAll()
        patience = min(patience * 2, Self.longestPatience)
        return true
    }

    mutating func interrupted() {
        patience = min(patience, Self.patienceAfterInterruption)
    }

    mutating func answered() {
        patience = Self.firstPatience
    }
}

extension ListedApp {
    static var playerHost: ListedApp? {
        let app = NSRunningApplication.current
        return playerHost(
            processID: app.processIdentifier,
            bundleID: app.bundleIdentifier,
            policy: app.activationPolicy,
            executable: app.executableURL,
            bundleExecutable: Bundle.main.executableURL
        )
    }

    static func playerHost(
        processID: Int32,
        bundleID: String?,
        policy: NSApplication.ActivationPolicy,
        executable: URL?,
        bundleExecutable: URL?
    ) -> ListedApp? {
        guard policy != .prohibited, let bundleID, let executable, let bundleExecutable,
            executable.resolvingSymlinksInPath().standardizedFileURL
                == bundleExecutable.resolvingSymlinksInPath().standardizedFileURL
        else { return nil }
        return ListedApp(processID: processID, bundleID: bundleID)
    }
}
