import AppKit
import CoreGraphics
import OSLog
import RecallCore
import ScreenCaptureKit

protocol CapturedDisplay: AnyObject, Sendable {
    var displayID: UInt32 { get }
    func start() async throws
    func retire()
    func stop() async
    func rest(_ resting: Bool) async
    func update(_ filter: SCContentFilter) async -> Bool
    func takeTicketDenial() -> Bool
    func steadyCounts() -> SteadyCounts?
    func picture(ownWindow: Bool)
}

extension CapturedDisplay {
    func picture(ownWindow: Bool) {}
}

private final class DisplayReference: @unchecked Sendable {
    weak var display: (any CapturedDisplay)?

    init(_ display: any CapturedDisplay) {
        self.display = display
    }
}

private struct SurveyedScreen: @unchecked Sendable {
    let content: SCShareableContent
    let plan: CaptureFilterPlan
}

public actor ScreenCaptureFrameSource: FrameSource {
    public static let refreshInterval: Duration = .seconds(2)
    public static let restingSurveyGap: Duration = .seconds(60)
    static let displaysChanged = "the displays changed"

    private var streams: [any CapturedDisplay] = []
    private var opening: UUID?
    private var shutdown: Task<Void, Never>?
    private var exclusions = ExclusionList.defaults
    private var unreadAddress = UnreadAddressPolicy.leaveOut
    private var recordingEvidence = false
    private var arrival = ArrivalBlock()
    private var presence: AppPresence?
    private var refreshTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var returnTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var presenceWatch: AppPresenceWatch?
    private let addresses = BrowserWindowAddresses()
    private var records = WindowRecords()
    private let leftOutPrograms = LeftOutPrograms.shared
    private var family = LeftOutFamily()
    private var leftOutNames = LeftOutNames()
    private var refresher: CoalescingRefresh?
    private var flow: FrameFlow? {
        didSet { surveyFailed = false }
    }
    private var surveyFailed = false
    private var receivedAtLastSurvey = 0
    private var streamsResting = false
    private(set) var lastSurveyAt = ContinuousClock.now
    private var surveyPace = SurveyPace()
    private var deliver: (@Sendable (ScreenFrame) -> Void)?
    private var reportStop: (@Sendable (String) -> Void)?
    private let deadline: CaptureDeadline
    private var session: UUID?
    private var isInterrupted = false
    private var quickStarts = 0
    private let detection: BrowserDetection
    private var windowEvents: BrowserWindowEvents?
    private var ownWindowCamera: OwnWindowCamera?

    public init(detection: BrowserDetection = .shared) {
        self.init(detection: detection, deadline: CaptureDeadline())
    }

    init(detection: BrowserDetection = .shared, deadline: CaptureDeadline) {
        self.detection = detection
        self.deadline = deadline
    }

    public func leftOutNote() async -> String? {
        guard let flow else { return nil }
        let filter = await flow.filterNote
        let exclusions = await flow.plan?.leftOutNote
        guard self.flow === flow else { return nil }
        let warning = surveyFailed ? "window survey failed, exclusions may be out of date" : nil
        let notes = [warning, filter, exclusions].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: ", ")
    }

    public func steadyCounts() async -> SteadyCounts? {
        let reports = streams.compactMap { $0.steadyCounts() }
        guard !reports.isEmpty else { return nil }
        return reports.reduce(into: SteadyCounts()) { $0.add($1) }
    }

    public func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw FrameSourceError.permissionMissing
        }
        guard opening == nil, shutdown == nil, flow == nil, streams.isEmpty else {
            throw CancellationError()
        }
        let token = UUID()
        opening = token
        defer { if opening == token { opening = nil } }
        family.follow(settings.exclusions.effectiveBundleIDs)
        leftOutNames = LeftOutNames()
        exclusions = settings.exclusions
        unreadAddress = settings.trial.unreadAddress
        recordingEvidence = settings.trial != .off
        let watch = DisplayWatch()
        let presence = recordingEvidence ? captureSurvey().newPresence() : nil
        self.presence = presence
        presence?.look()
        let startedAt = ContinuousClock.now
        settings.ledger.countSurvey { $0.enumerations += 1 }
        let surveyed: SurveyedScreen
        do {
            surveyed = try await deadline.run(within: startLimit) {
                try await self.surveyScreen()
            }
        } catch {
            if opening == token {
                startFailed(error)
                records = WindowRecords()
            }
            throw error
        }
        let (content, plan) = (surveyed.content, surveyed.plan)
        try Task.checkCancellation()
        guard opening == token else { throw CancellationError() }
        guard !content.displays.isEmpty else { throw FrameSourceError.noDisplays }
        let stopped: @Sendable (String) -> Void = { reason in
            Task {
                if reason != Self.displaysChanged { await self.interrupted(token) }
                onStop(reason)
            }
        }
        deliver = onFrame
        reportStop = stopped
        session = token
        let flow = FrameFlow(
            maxFramesPerSecond: settings.maxFramesPerSecond,
            displays: content.displays.count,
            exclusions: exclusions,
            ledger: settings.ledger,
            presence: presence,
            missed: settings.missed,
            longestHold: HeldFrames.longestHold(for: settings.trial),
            leftOut: unreadAddress == .saveEveryWindow
                ? LeftOutWatch(names: leftOutNames) : nil
        )
        settings.ledger.surveyTook(ContinuousClock.now - startedAt)
        await beginFlow(
            flow,
            plan: plan,
            displays: content.displays.map(\.displayID),
            startedAt: startedAt,
            arrival: settings.arrival
        )
        Self.log(plan)
        do {
            for display in content.displays {
                try Task.checkCancellation()
                guard opening == token else { throw CancellationError() }
                let filter = content.filter(for: display, plan: plan)
                settings.ledger.countSurvey { $0.startupFilters += 1 }
                let displayFrame = display.frame
                let stream = try DisplayStream(
                    display: display,
                    filter: filter,
                    settings: settings,
                    fillTicket: { flow.fillTicket(onDisplay: $0, at: displayFrame) },
                    onFrame: gated(
                        flow: flow,
                        displayFrame: displayFrame,
                        arrival: settings.arrival
                    ),
                    onStop: stopped
                )
                try await startDisplay(stream)
            }
            guard opening == token else { throw CancellationError() }
            quickStarts = 0
            watchForChanges(flow: flow, onStop: stopped)
            watchDisplays(watch, onStop: stopped)
            photographOwnWindows(for: flow, showsCursor: settings.trial.steadySampling)
        } catch {
            if opening == token { await stop() }
            throw error
        }
    }

    func startDisplay(_ display: any CapturedDisplay) async throws {
        guard shutdown == nil else {
            display.retire()
            await display.stop()
            throw CancellationError()
        }
        streams.append(display)
        do {
            try await deadline.run(within: startLimit) { try await display.start() }
            try Task.checkCancellation()
            guard streams.contains(where: { $0 === display }) else { throw CancellationError() }
        } catch {
            if streams.contains(where: { $0 === display }) {
                startFailed(error)
                await stop()
            }
            throw error
        }
    }

    func beginFlow(
        _ flow: FrameFlow,
        plan: CaptureFilterPlan,
        displays: [UInt32],
        startedAt: ContinuousClock.Instant = .now,
        arrival: ArrivalBlock = ArrivalBlock()
    ) async {
        self.flow = flow
        self.arrival = arrival
        lastSurveyAt = startedAt
        await flow.started(plan: plan, displays: displays)
    }

    public func stop() async {
        if let shutdown {
            await shutdown.value
            return
        }
        opening = nil
        let closing = streams
        streams = []
        let previous = flow
        flow = nil
        deliver = nil
        reportStop = nil
        for stream in closing { stream.retire() }
        if previous != nil { OwnWindows.shared.onChange(nil) }
        ownWindowCamera?.stop()
        ownWindowCamera = nil
        refreshTask?.cancel()
        refreshTask = nil
        retryTask?.cancel()
        retryTask = nil
        returnTask?.cancel()
        returnTask = nil
        refresher = nil
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        presenceWatch?.stop()
        presenceWatch = nil
        streamsResting = false
        surveyPace = SurveyPace()
        windowEvents?.stop()
        windowEvents = nil
        records = WindowRecords()
        let stopLimit = isInterrupted ? deadline.stopAfterInterruption : deadline.stop
        isInterrupted = false
        session = nil
        let task = Task {
            await previous?.stopped()
            await withTaskGroup(of: Void.self) { group in
                for stream in closing {
                    group.addTask { await self.close(stream, within: stopLimit) }
                }
            }
            shutdown = nil
        }
        shutdown = task
        await task.value
    }

    private var startLimit: Duration {
        let limits = deadline.startsAfterInterruption
        guard quickStarts > 0, quickStarts <= limits.count else { return deadline.start }
        return limits[limits.count - quickStarts]
    }

    private func startFailed(_ error: any Error) {
        guard error as? FrameSourceError == .notAnswering else { return }
        isInterrupted = !streams.isEmpty
        quickStarts = max(0, quickStarts - 1)
    }

    func interrupted(_ stopped: UUID?) {
        guard stopped == session else { return }
        isInterrupted = true
        quickStarts = deadline.startsAfterInterruption.count
    }

    private nonisolated func close(
        _ stream: any CapturedDisplay,
        within limit: Duration
    ) async {
        let answer: Void? = try? await deadline.run(within: limit) { await stream.stop() }
        if answer == nil {
            Logger(subsystem: "io.github.harsha0912.recall", category: "visual").error(
                "gave up on stopping a display stream that macOS did not answer"
            )
        }
    }

    private func surveyScreen() async throws -> SurveyedScreen {
        let (content, plan) = try await survey()
        return SurveyedScreen(content: content, plan: plan)
    }

    func reportStops(to handler: @escaping @Sendable (String) -> Void) {
        reportStop = handler
    }

    private func stoppedAnswering(_ flow: FrameFlow) {
        guard self.flow === flow, let report = reportStop else { return }
        reportStop = nil
        report(FrameSourceError.notAnswering.description)
    }

    private func refresh(for flow: FrameFlow) async {
        guard self.flow === flow else { return }
        await refresher?.request()
    }

    private func lookAgain(for flow: FrameFlow) async {
        returnTask = nil
        await refresh(for: flow)
    }

    func periodicRefresh(for flow: FrameFlow, resting: Bool) async {
        guard self.flow === flow, !Task.isCancelled else { return }
        flow.presence?.look()
        await restStreams(resting)
        guard self.flow === flow, !Task.isCancelled else { return }
        flow.gate.lookForOwnWindow()
        let denied = streams.map { $0.takeTicketDenial() }.contains(true)
        let due = surveyPace.due(
            resting: resting,
            heldFrames: flow.held.count + flow.ownPictures.count,
            sinceLast: ContinuousClock.now - lastSurveyAt,
            ticketDenied: denied
        )
        if due { await refresh(for: flow) }
        guard self.flow === flow, !Task.isCancelled else { return }
        guard !arrival.isBlocked() else { return }
        for stream in streams
        where flow.gate.owesPicture(on: stream.displayID)
            || flow.takeMissedPicture(on: stream.displayID)
        {
            stream.picture(ownWindow: false)
        }
    }

    static func surveyDue(resting: Bool, heldFrames: Int, sinceLast: Duration) -> Bool {
        !resting || heldFrames > 0 || sinceLast >= restingSurveyGap
    }

    private func restStreams(_ resting: Bool) async {
        guard !Task.isCancelled, flow != nil, resting != streamsResting else { return }
        streamsResting = resting
        let current = flow
        let late = current.map { flow in
            deadline.watch(within: deadline.refresh) { [weak self] in
                await self?.stoppedAnswering(flow)
            }
        }
        defer { late?.cancel() }
        for reference in streams.map(DisplayReference.init) {
            guard flow === current, !Task.isCancelled else { return }
            await reference.display?.rest(resting)
        }
    }

    func gated(
        flow: FrameFlow,
        displayFrame: CGRect,
        arrival: ArrivalBlock
    ) -> @Sendable (ScreenFrame) -> Void {
        { [weak self] frame in
            guard !arrival.isBlocked() else {
                flow.ledger.received()
                flow.ledger.dropped(.away)
                return
            }
            if flow.arrived(frame, onDisplayAt: displayFrame) {
                Task { await self?.refresh(for: flow) }
            }
        }
    }

    private func survey(
        watch: SurveyWatch? = nil
    ) async throws -> (SCShareableContent, CaptureFilterPlan) {
        try await captureSurvey().take { watch?.phase($0) }
    }

    func captureSurvey() -> CaptureSurvey {
        CaptureSurvey(
            exclusions: exclusions,
            unreadAddress: unreadAddress,
            recordingEvidence: recordingEvidence,
            detection: detection,
            addresses: addresses,
            records: records,
            family: family,
            names: leftOutNames,
            leftOutPrograms: leftOutPrograms,
            presence: presence
        )
    }

    func repeatSurvey<Snapshot>(
        for flow: FrameFlow,
        take: @Sendable (isolated ScreenCaptureFrameSource) async throws -> Snapshot
    ) async -> Snapshot? {
        do {
            flow.ledger.countSurvey { $0.enumerations += 1 }
            let snapshot = try await take(self)
            guard self.flow === flow else { return nil }
            if !Task.isCancelled { surveyFailed = false }
            return snapshot
        } catch {
            if self.flow === flow, !Task.isCancelled, !(error is CancellationError) {
                surveyFailed = true
            }
            return nil
        }
    }

    typealias Survey =
        @Sendable (isolated ScreenCaptureFrameSource, SurveyWatch) async throws ->
        (SCShareableContent, CaptureFilterPlan)

    func makeRefresher(for flow: FrameFlow, survey: @escaping Survey) -> CoalescingRefresh {
        CoalescingRefresh { [weak self] in
            await self?.refreshOnce(for: flow, survey: survey)
        }
    }

    private func refreshOnce(for flow: FrameFlow, survey: Survey) async {
        guard !Task.isCancelled, !streams.isEmpty, self.flow === flow, await flow.maySurvey,
            self.flow === flow, !Task.isCancelled
        else { return }
        let startedAt = ContinuousClock.now
        lastSurveyAt = startedAt
        let watch = flow.ledger.surveys
        let received = flow.ledger.snapshot.received
        watch.begin(afterWaiting: !streamsResting && received - receivedAtLastSurvey >= 2)
        receivedAtLastSurvey = received
        defer { watch.finish() }
        let late = deadline.watch(within: deadline.refresh) { [weak self] in
            await self?.stoppedAnswering(flow)
        }
        defer { late.cancel() }
        let surveyResult = await repeatSurvey(for: flow) { source in
            try await survey(source, watch)
        }
        guard let (content, plan) = surveyResult, !streams.isEmpty, self.flow === flow else {
            return
        }
        watch.phase("filter update")
        nonisolated(unsafe) let snapshot = content
        let targets = streams.map(DisplayReference.init)
        let deliver = deliver
        let looking = captureSurvey().keepLooking()
        defer { looking?.cancel() }
        let result = await Self.updateFilters(
            flow: flow,
            startedAt: startedAt,
            plan: plan,
            displays: streams.map(\.displayID),
            makeFilter: { id in
                guard let display = snapshot.displays.first(where: { $0.displayID == id }) else {
                    return nil
                }
                return snapshot.filter(for: display, plan: plan)
            },
            update: { id, filter in
                guard !Task.isCancelled,
                    let stream = targets.first(where: { $0.display?.displayID == id })?.display
                else {
                    return false
                }
                return await stream.update(filter)
            },
            early: { frames in
                for frame in frames { deliver?(frame) }
            }
        )
        guard self.flow === flow else { return }
        if result.filterChanged {
            Self.log(plan)
        }
        if let delay = result.retryIn {
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.refresh(for: flow)
            }
        }
        returnTask?.cancel()
        returnTask = leftOutNames.untilBack.map { wait in
            Task { [weak self] in
                guard (try? await Task.sleep(for: wait)) != nil else { return }
                await self?.lookAgain(for: flow)
            }
        }
        for frame in result.released {
            self.deliver?(frame)
        }
        if flow.gate.ownWindowNeedsPicture {
            for stream in streams { stream.picture(ownWindow: true) }
        }
    }

    static func updateFilters(
        flow: FrameFlow,
        startedAt: ContinuousClock.Instant,
        plan: CaptureFilterPlan,
        displays: [UInt32],
        makeFilter: @Sendable (UInt32) -> SCContentFilter?,
        update: @Sendable (UInt32, SCContentFilter) async -> Bool,
        early: (@Sendable ([ScreenFrame]) -> Void)? = nil
    ) async -> FrameFlow.Surveyed {
        flow.ledger.countSurvey { $0.displayChecks += displays.count }
        return await flow.surveyed(
            startedAt: startedAt,
            plan: plan,
            displays: displays,
            early: early
        ) { id in
            guard let filter = makeFilter(id) else { return false }
            flow.ledger.countSurvey {
                $0.filtersBuilt += 1
                $0.updatesAttempted += 1
            }
            let succeeded = await update(id, filter)
            if succeeded { flow.ledger.countSurvey { $0.updatesSucceeded += 1 } }
            return succeeded
        }
    }

    private static func log(_ plan: CaptureFilterPlan) {
        let leftOut = plan.exceptedWindowIDs.count
        Logger(subsystem: "io.github.harsha0912.recall", category: "visual").log(
            """
            visual filter: \(plan.streamProcessIDs.count) apps, \(leftOut) windows \
            left out, \(plan.clearedBrowserWindows.count) browser windows cleared
            """
        )
    }

    private func photographOwnWindows(for flow: FrameFlow, showsCursor: Bool) {
        let arrival = arrival
        let camera = OwnWindowCamera(
            windows: .shared,
            isBlocked: { arrival.isBlocked() },
            isIdle: { UserInput.isResting() },
            take: OwnWindowDrawing.drawn(showsCursor: showsCursor),
            deliver: { flow.pictured($0) }
        )
        ownWindowCamera = camera
        OwnWindows.shared.onChange { camera.look() }
        camera.look()
    }

    func watchDisplays(
        _ watch: DisplayWatch,
        center: NotificationCenter = .default,
        onStop: @escaping @Sendable (String) -> Void
    ) {
        observers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: nil
            ) { _ in onStop(Self.displaysChanged) }
        )
        if watch.changedDuringStart { onStop(Self.displaysChanged) }
    }

    private func watchForChanges(flow: FrameFlow, onStop: @escaping @Sendable (String) -> Void) {
        refresher = makeRefresher(for: flow) { source, watch in
            try await source.survey(watch: watch)
        }
        let host = LiveBrowserWatchHost(detection: detection, exclusions: exclusions)
        let events = BrowserWindowEvents(host: host)
        windowEvents = events
        events.start { [weak self] in
            flow.windowAppeared(at: ContinuousClock.now)
            Task { await self?.refresh(for: flow) }
        }
        let center = NSWorkspace.shared.notificationCenter
        presenceWatch = flow.presence.flatMap { $0.refusesAll ? nil : AppPresenceWatch($0) }
        let survey = captureSurvey()
        let looks =
            unreadAddress == .saveEveryWindow
            ? CoalescingRefresh { survey.rememberStartedPrograms() } : nil
        for name in AppPresenceWatch.changes {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    if let looks { Task(priority: .userInitiated) { await looks.request() } }
                    Task { await self?.refresh(for: flow) }
                }
            )
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.refreshInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.periodicRefresh(for: flow, resting: UserInput.isResting())
            }
        }
    }
}
