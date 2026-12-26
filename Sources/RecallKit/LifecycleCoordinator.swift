import Foundation
import RecallCore

@MainActor
public final class LifecycleCoordinator {
    public static let probesBeforeUnlock = 2
    public static let sleepDeadline: TimeInterval = 20

    public let gate: AwayGate
    public let control: RecordingControl
    public var sources: LiveSources? {
        didSet {
            sourcesRunning = false
            stillStopping = []
            trouble = []
            pauseConfirmed = true
            if let sources {
                Task { [weak self] in
                    await sources.onChange {
                        Task { @MainActor in self?.readAgain(sources) }
                    }
                }
            }
            publish()
        }
    }
    public var visualRecordAllowed = true {
        didSet { publish() }
    }
    public var onChange: (LifecycleStatus) -> Void = { _ in }
    public private(set) var asleep = false
    public private(set) var running = false
    public private(set) var status: LifecycleStatus

    private let now: () -> Date
    private let wait: @Sendable (TimeInterval) async throws -> Void
    private var probe: () -> SessionProbe = { .unknown }
    private var systemSource: (any SystemStateSource)?
    private var tail: Task<Void, Never>?
    private var resumeOnWake = false
    private var followsRequests = false
    private var unlockedProbes = 0
    private var handledSimulation: Date?
    private var sourcesRunning = false
    private var stillStopping: [String] = []
    private var trouble: SourceTrouble = []
    private var wasPaused: Bool
    private var pauseConfirmed = true
    private var pauseLooks = 0
    private var pauseLook: Task<Void, Never>?
    private var transitionsInFlight = 0
    private var vetoedNotices: Set<AwayReason> = []
    private var lockNoticed = false
    private let lockCheck: LockCheck

    public init(
        gate: AwayGate,
        control: RecordingControl,
        lockCheckStore: any LockCheckStore,
        builds: any SystemBuildSource,
        now: @escaping () -> Date = Date.init,
        wait: @escaping @Sendable (TimeInterval) async throws -> Void = Waits.seconds
    ) {
        self.gate = gate
        self.control = control
        self.now = now
        self.wait = wait
        lockCheck = LockCheck(store: lockCheckStore, builds: builds, now: now)
        let saved = control.currentOrPaused()
        handledSimulation = saved.simulation?.requestedAt
        wasPaused = saved.paused
        status = LifecycleStatus(
            subsystems: SubsystemStates.derive(
                wanted: false,
                running: false,
                asleep: false,
                away: [],
                control: RecordingState(),
                visualRecordAllowed: true
            )
        )
    }

    package enum SessionEvidence: Equatable {
        case unavailable
        case needsCalibration
        case confirmed

        @MainActor
        init(_ current: SessionProbe, lockCheck: LockCheck) {
            guard current.showsDisplayAwake else {
                self = .unavailable
                return
            }
            if lockCheck.readsUnlocked(current) {
                self = .confirmed
            } else if current.screenLocked == nil, current.onConsole == true {
                self = .needsCalibration
            } else {
                self = .unavailable
            }
        }
    }

    package var sessionEvidence: SessionEvidence {
        guard !asleep, !gate.isAway, !gate.stopsAudio, systemSource != nil else {
            return .unavailable
        }
        return SessionEvidence(probe(), lockCheck: lockCheck)
    }

    package var confirmedSession: Bool { sessionEvidence == .confirmed }

    public func attach(_ source: any SystemStateSource) {
        systemSource = source
        probe = { [weak source] in source?.probe() ?? .unknown }
        source.start { [weak self] event, acknowledge in
            self?.handle(event, origin: .system, acknowledge: acknowledge)
        }
        lockWins()
        publish()
    }

    public func detach() {
        systemSource?.stop()
        systemSource = nil
    }

    @discardableResult
    public func enqueue(_ work: @escaping @Sendable (LiveSources) async -> Void) -> Task<
        Void, Never
    >? {
        enqueue(work, transition: false)
    }

    @discardableResult
    private func enqueue(
        _ work: @escaping @Sendable (LiveSources) async -> Void,
        transition: Bool
    ) -> Task<Void, Never>? {
        guard let sources else { return nil }
        let previous = tail
        if transition {
            transitionsInFlight += 1
        }
        let task = Task {
            await previous?.value
            await work(sources)
            let report = await sources.report()
            if transition {
                transitionsInFlight -= 1
            }
            sourcesReported(report, from: sources)
        }
        tail = task
        return task
    }

    private func sourcesReported(_ report: LiveSources.Report, from reporter: LiveSources) {
        guard reporter === sources else { return }
        sourcesRunning = report.running
        stillStopping = report.stillStopping
        trouble = report.trouble
        pauseConfirmed = report.pauseConfirmed
        publish()
        lookAgainWhilePausing()
    }

    public var isPausing: Bool { wasPaused && running && !asleep && !pauseConfirmed }

    private func followPause(_ paused: Bool) {
        guard paused != wasPaused else { return }
        wasPaused = paused
        pauseConfirmed = !paused || !running
        pauseLooks = 0
        lookAgainWhilePausing()
    }

    private func lookAgainWhilePausing() {
        guard isPausing, pauseLook == nil else { return }
        pauseLooks += 1
        let delay: Duration = pauseLooks <= 20 ? .milliseconds(250) : .seconds(5)
        pauseLook = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            pauseLook = nil
            guard isPausing, let sources else { return }
            readAgain(sources)
        }
    }

    private func readAgain(_ reporter: LiveSources) {
        guard reporter === sources else { return }
        enqueue { _ in }
    }

    public func sourceLinesRead(_ lines: [String], from reporter: LiveSources) {
        guard sourcesRunning, SourceTrouble(lines: lines) != trouble else { return }
        readAgain(reporter)
    }

    public func idle() async {
        var seen: Task<Void, Never>?
        while let current = tail, current != seen {
            await current.value
            seen = current
        }
    }

    public func startSources() {
        guard sources != nil, !running else { return }
        guard !asleep else {
            resumeOnWake = true
            return
        }
        lockWins()
        running = true
        followsRequests = false
        enqueue({ [control] in await $0.start(control: control) }, transition: true)
        publish()
    }

    @discardableResult
    package func stopSourcesButFollowRequests() -> Task<Void, Never>? {
        resumeOnWake = false
        followsRequests = true
        guard running else { return enqueue { await $0.followRequestsWhileStopped() } }
        running = false
        sources?.endStartRetries()
        defer { publish() }
        return enqueue({ await $0.stopButFollowRequests() }, transition: true)
    }

    public func stopSources() {
        resumeOnWake = false
        guard running else {
            if followsRequests { enqueue { await $0.followLastRequest() } }
            return
        }
        running = false
        sources?.endStartRetries()
        enqueue({ await $0.stop() }, transition: true)
        publish()
    }

    public func forgetSources() {
        sources?.endStartRetries()
        running = false
        resumeOnWake = false
        sources = nil
    }

    public func controlChanged() {
        publish()
    }

    public func setNote(_ note: String?) {
        status.note = note
        publish()
    }

    public func handle(
        _ event: SystemEvent,
        origin: TransitionOrigin = .system,
        acknowledge: SleepAcknowledgement? = nil
    ) {
        var outcome = "handled"
        let lockReason: AwayReason = origin == .simulated ? .simulatedLock : .screenLocked
        switch event {
        case .sleep:
            outcome = goToSleep()
            if let acknowledge {
                acknowledgeWhenStopped(acknowledge)
            }
        case .wake:
            outcome = wakeUp()
        case .lock:
            if origin == .system {
                lockNoticed = true
                lockCheck.lockNoticeArrived(probe())
            }
            enterLocked(lockReason)
        case .unlock:
            leave(lockReason, vetoed: origin == .system && probe().showsLocked)
        case .displaySleep:
            setAway(.displayAsleep, true)
        case .displayWake:
            setAway(.displayAsleep, false)
            setAway(.darkWake, false)
        case .screensaverStart:
            setAway(.screensaver, true)
        case .screensaverStop:
            setAway(.screensaver, false)
        case .sessionResign:
            enterLocked(.otherUser)
        case .sessionActive:
            leave(.otherUser, vetoed: probe().showsOtherUser)
        case .powerAdapter:
            status.power = "power adapter"
        case .powerBattery:
            status.power = "battery"
        }
        status.lastTransition = event.rawValue
        status.origin = origin.rawValue
        status.at = now()
        status.outcome = outcome
        publish()
    }

    public func handleSimulation(_ request: SimulationRequest?, refusal: String?) {
        guard let request, request.requestedAt != handledSimulation else { return }
        handledSimulation = request.requestedAt
        if let refusal {
            answer(request, refused: refusal)
            return
        }
        guard let event = SystemEvent(rawValue: request.event),
            SystemEvent.simulatable.contains(event)
        else {
            answer(request, refused: "unknown transition \(request.event)")
            return
        }
        handle(event, origin: .simulated)
        let last = tail
        Task {
            await last?.value
            self.answer(request, refused: nil)
        }
    }

    public func reconcile() {
        guard !asleep else { return }
        let seen = probe()
        if seen.showsDisplayAwake, gate.contains(.darkWake) {
            setAway(.darkWake, false)
            status.note = "the display came on without a notice, so capture resumed"
            publish()
        }
        if seen.showsLocked || seen.showsOtherUser {
            unlockedProbes = 0
            if seen.showsLocked, lockNoticed {
                lockCheck.confirm()
            }
            let hadCallMode = (try? control.read())?.callMode == true
            if lockWins(seen) {
                let ended = hadCallMode && (try? control.read())?.callMode == false
                status.note =
                    "the screen was locked without a notice, so capture stopped"
                    + (ended ? " and call mode turned off" : "")
                publish()
            }
            return
        }
        if !vetoedNotices.isEmpty {
            let pending = vetoedNotices
            vetoedNotices = []
            pending.forEach { setAway($0, false) }
            status.note =
                "the session reads as unlocked after an earlier notice, so capture resumed"
            publish()
            return
        }
        guard lockCheck.readsUnlocked(seen),
            gate.contains(.screenLocked) || gate.contains(.otherUser)
        else {
            unlockedProbes = 0
            return
        }
        unlockedProbes += 1
        guard unlockedProbes >= Self.probesBeforeUnlock else { return }
        unlockedProbes = 0
        setAway(.screenLocked, false)
        setAway(.otherUser, false)
        status.note = "the screen was unlocked without a notice, so capture resumed"
        publish()
    }

    private func goToSleep() -> String {
        guard !asleep else { return "ignored: already asleep" }
        gate.setSleeping(true)
        asleep = true
        resumeOnWake = running
        if running {
            running = false
            sources?.endStartRetries()
            enqueue({ await $0.stop() }, transition: true)
        }
        return "handled"
    }

    private func wakeUp() -> String {
        guard asleep else { return "ignored: already awake" }
        asleep = false
        let seen = probe()
        setAway(.darkWake, !seen.showsDisplayAwake)
        lockWins(seen)
        gate.setSleeping(false)
        if resumeOnWake, sources != nil {
            running = true
            enqueue({ [control] in await $0.start(control: control) }, transition: true)
        }
        resumeOnWake = false
        return "handled"
    }

    private func acknowledgeWhenStopped(_ acknowledge: SleepAcknowledgement) {
        let last = tail
        let deadline = Self.sleepDeadline
        let wait = self.wait
        Task {
            await last?.value
            guard !acknowledge.isDone else { return }
            acknowledge()
            if self.stillStopping.isEmpty {
                self.setNote("every source stopped and saved before sleep")
            } else {
                self.setNote(
                    "sleep went ahead while \(self.stillStopping.joined(separator: ", ")) "
                        + "had not stopped after \(Int(LiveSources.stopTimeout)) s"
                )
            }
        }
        Task {
            try? await wait(deadline)
            guard !acknowledge.isDone else { return }
            acknowledge()
            self.setNote(
                "sleep went ahead after \(Int(deadline)) s before every source had stopped"
            )
        }
    }

    @discardableResult
    private func lockWins(_ seen: SessionProbe? = nil) -> Bool {
        let seen = seen ?? probe()
        var changed = false
        if seen.showsLocked, !gate.contains(.screenLocked) {
            enterLocked(.screenLocked)
            changed = true
        }
        if seen.showsOtherUser, !gate.contains(.otherUser) {
            enterLocked(.otherUser)
            changed = true
        }
        return changed
    }

    private func leave(_ reason: AwayReason, vetoed: Bool) {
        guard vetoed, gate.contains(reason) else {
            vetoedNotices.remove(reason)
            setAway(reason, false)
            return
        }
        vetoedNotices.insert(reason)
        status.note =
            "a notice said the session came back while it still reads as away, "
            + "so capture stays stopped"
    }

    private func enterLocked(_ reason: AwayReason) {
        vetoedNotices.remove(reason)
        setAway(reason, true)
        endCallMode(
            because: reason == .otherUser
                ? "another user took over the screen" : "the screen locked"
        )
    }

    private func setAway(_ reason: AwayReason, _ active: Bool) {
        if reason == .screenLocked, !active {
            lockNoticed = false
        }
        guard gate.set(reason, active: active), running, !asleep else { return }
        enqueue { [control] in await $0.follow(control) }
    }

    private func endCallMode(because why: String) {
        guard (try? control.read()) != nil else { return }
        var wasOn = false
        do {
            try control.update {
                wasOn = wasOn || $0.callMode
                $0.callMode = false
            }
            guard wasOn else { return }
            status.note = "call mode turned off because \(why)"
        } catch {
            status.note = "call mode could not be turned off: \(error)"
        }
    }

    private func answer(_ request: SimulationRequest, refused: String?) {
        status.handledRequestAt = request.requestedAt
        status.refusedRequest = refused.map { "\(request.event): \($0)" }
        publish()
    }

    private func publish() {
        let saved = control.currentOrPaused()
        followPause(saved.paused)
        status.asleep = asleep
        status.away = gate.activeReasons.map(\.rawValue)
        status.stillStopping = stillStopping.isEmpty ? nil : stillStopping
        status.lockCheck = lockCheck.line
        status.subsystems = SubsystemStates.derive(
            wanted: running,
            running: transitionsInFlight == 0 ? sourcesRunning : nil,
            asleep: asleep,
            away: gate.activeReasons,
            control: saved,
            visualRecordAllowed: visualRecordAllowed,
            trouble: trouble,
            pausing: isPausing
        )
        onChange(status)
    }
}
