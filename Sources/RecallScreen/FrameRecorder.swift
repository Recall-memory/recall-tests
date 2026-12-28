import CoreGraphics
import Foundation
import RecallCore
import RecallStorage

public actor FrameRecorder: CaptureSource {
    public nonisolated let name = "Visual record"

    public static let defaultSegmentDuration: TimeInterval = 300
    public static let segmentSecondsKey = "RECALL_VIDEO_SEGMENT_SECONDS"
    static let quietLimit: Duration = .seconds(20)

    public static func segmentDuration(environment: [String: String]) -> TimeInterval {
        guard let text = environment[segmentSecondsKey], let seconds = TimeInterval(text),
            (10...defaultSegmentDuration).contains(seconds)
        else { return defaultSegmentDuration }
        return seconds
    }

    let context: CaptureContext
    let source: any FrameSource
    let frontWindow: any FrontWindowCheck
    let saver: SegmentSaver
    let segmentDuration: TimeInterval
    let now: @Sendable () -> Date
    let makeEncoder: MakeVideoEncoder?
    let encoderWait: EncoderWait
    var encoderCalls: [UUID: EncoderCall] = [:]
    var refusedPictures: [UInt32: RefusedPictures] = [:]
    let videoSpace: VideoSpace
    let savedControl: (@Sendable () -> RecordingState)?
    var spaceWatch: Task<Void, Never>?
    var removals: Task<Void, Never>?
    let removalInterval: Duration
    var videoGap = VideoGap()
    let isAway: @Sendable () -> Bool
    let recentFrames: RecentFrames?
    let liveCoverage: CaptureCoverage?

    var keeper: FrameKeeper
    var missed: MissedPictures?
    var openSegments: [UInt32: OpenSegment] = [:]
    var counts = FrameCounts()
    var problem: String?
    var lastFailure: String?
    var discardedUntil: ContinuousClock.Instant?
    var discardCount = 0
    var bufferDiscards = 0 { didSet { patience.discarded() } }
    var closingDiscards = 0
    var deletes = 0
    var answeredDelete: Date?
    var privacySkip = PrivacySkip()
    var session: CaptureSessionID?
    var rules: RecordedRules?
    var localOnlyDisplays: Set<UInt32> = []
    var ownWindowDisplays: [UInt32: UUID] = [:]

    var state = RecordingState()
    private var newest = NewestChange()
    var trialInEffect = VisualTrial.off
    var listInEffect = 0
    var started = false
    var capturing = false { didSet { patience.capture(capturing) } }
    var inbox: FrameInbox?
    let ledger: FrameLedger
    var consumer: Task<Void, Never>?
    var lastChange: Task<Void, Never>?
    var captureCount = 0
    var failuresInARow = 0
    var capturingSince: ContinuousClock.Instant?
    var restartTask: Task<Void, Never>?
    var saving: Task<Void, Never>?
    var settling: [SettlingSegment] = []
    var appending: Set<ObjectIdentifier> = []
    var earlyCut: EarlyCut?
    var earlyCutEnd: Task<Void, Never>?
    var earlySaves: [UUID: Task<Void, Never>] = [:]
    var lastEarlySave: Date?
    var renewals: [UInt32: Task<Void, Never>] = [:]
    var lastEarlySaveTask: Task<Void, Never>?
    let earlySaveTiming: EarlySaveTiming
    let saveQueue = DispatchQueue(label: "recall.frame-recorder.save")
    let patience = SavePatience()
    let restartTiming: RestartTiming
    let displaysAwake: @Sendable () -> Bool

    public init(
        context: CaptureContext,
        isAway: @escaping @Sendable () -> Bool = { false },
        recentFrames: RecentFrames? = nil,
        reportsSurveyCounts: Bool = false,
        liveCoverage: CaptureCoverage? = nil,
        savedControl: (@Sendable () -> RecordingState)? = nil
    ) {
        let detection = BrowserDetection(config: context.config)
        self.init(
            context: context,
            source: ScreenCaptureFrameSource(detection: detection),
            frontWindow: AccessibilityFrontWindowCheck(
                exclusions: context.config.exclusions,
                live: context.exclusions,
                detection: detection
            ),
            segmentDuration: Self.segmentDuration(environment: ProcessInfo.processInfo.environment),
            now: { Date() },
            makeEncoder: nil,
            ledger: FrameLedger(reportsSurveyCounts: reportsSurveyCounts),
            isAway: isAway,
            recentFrames: recentFrames,
            liveCoverage: liveCoverage,
            savedControl: savedControl
        )
    }

    public init(
        context: CaptureContext,
        source: any FrameSource,
        frontWindow: any FrontWindowCheck,
        segmentDuration: TimeInterval = defaultSegmentDuration,
        now: @escaping @Sendable () -> Date = { Date() },
        recentFrames: RecentFrames? = nil
    ) {
        self.init(
            context: context,
            source: source,
            frontWindow: frontWindow,
            segmentDuration: segmentDuration,
            now: now,
            makeEncoder: nil,
            restartTiming: RestartTiming(),
            recentFrames: recentFrames
        )
    }

    init(
        context: CaptureContext,
        source: any FrameSource,
        frontWindow: any FrontWindowCheck,
        segmentDuration: TimeInterval,
        now: @escaping @Sendable () -> Date,
        makeEncoder: MakeVideoEncoder?,
        encoderWait: EncoderWait = EncoderWait(),
        restartTiming: RestartTiming = RestartTiming(),
        busyRetry: BusyRetry = .standard,
        ledger: FrameLedger = FrameLedger(),
        displaysAwake: @escaping @Sendable () -> Bool = FrameRecorder.anyDisplayAwake,
        isAway: @escaping @Sendable () -> Bool = { false },
        recentFrames: RecentFrames? = nil,
        liveCoverage: CaptureCoverage? = nil,
        earlySaveTiming: EarlySaveTiming = EarlySaveTiming(),
        videoSpace: VideoSpace = VideoSpace(),
        removalInterval: Duration = .seconds(10),
        savedControl: (@Sendable () -> RecordingState)? = nil
    ) {
        self.videoSpace = videoSpace
        self.removalInterval = removalInterval
        self.savedControl = savedControl
        answeredDelete = (savedControl?().discardBuffersRequestedAt).flatMap { request in
            abs(now().timeIntervalSince(request)) < FrameRecorder.deleteReach ? nil : request
        }
        self.recentFrames = recentFrames
        self.liveCoverage = liveCoverage
        self.earlySaveTiming = earlySaveTiming
        self.makeEncoder = makeEncoder
        self.encoderWait = encoderWait
        self.isAway = isAway
        self.restartTiming = restartTiming
        self.context = context
        self.source = source
        self.frontWindow = frontWindow
        self.saver = SegmentSaver(
            database: context.database,
            mediaFiles: context.mediaFiles,
            busyRetry: busyRetry
        )
        self.segmentDuration = segmentDuration
        self.now = now
        self.keeper = FrameKeeper(maxFramesPerSecond: context.visualRecord.maxFramesPerSecond)
        self.ledger = ledger
        self.displaysAwake = displaysAwake
    }

    @Sendable static func anyDisplayAwake() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsAsleep($0) == 0 }
    }

    func activity() -> String {
        guard let quiet = ledger.quiet(), quiet >= Self.quietLimit, displaysAwake() else {
            return "recording"
        }
        return "no frames from macOS for \(quiet.components.seconds) s"
    }

    public func start() async throws {
        started = true
        finishRemovals()
        await followState()
    }

    public func stop() async {
        liveCoverage?.forgetStops()
        started = false
        removals?.cancel()
        removals = nil
        restartTask?.cancel()
        restartTask = nil
        await followState()
    }

    public func apply(_ state: RecordingState, order: Int) async {
        guard newest.allows(state, order: order) else { return }
        await apply(state)
    }

    public func apply(_ state: RecordingState) async {
        let changedAt = now()
        if state.paused != self.state.paused { discardedUntil = .now }
        if state.paused && !self.state.paused {
            if videoGap.hold != nil {
                bufferDiscards += 1
                discardOpenSegments()
            } else {
                dropOpenSegments()
            }
        }
        self.state = state
        let reason = stopReason
        await followState()
        liveCoverage?.stopped(started ? reason : nil, at: changedAt)
    }

    private var stopReason: BlockReason? {
        guard started, context.visualRecord.enabled, state.visualRecordEnabled,
            state.visualTrial != .off
        else { return nil }
        if state.paused { return .paused }
        return state.isAway || state.screenAway ? .away : nil
    }

    public func statusLine() async -> String {
        let line = await recordingLine()
        guard let leftAfterDelete else { return line }
        return line + ", \(leftAfterDelete)"
    }

    private func recordingLine() async -> String {
        if !context.visualRecord.enabled || !state.visualRecordEnabled {
            return "off (text only)"
        }
        if state.paused {
            return "paused"
        }
        if state.isAway || state.screenAway {
            return "paused while away"
        }
        if let note = encoderNote() {
            return note + videoGap.summary
        }
        if let problem {
            return problem + videoGap.summary
        }
        if started, let reason = videoGap.hold {
            return "stopped (\(reason.message))" + videoGap.summary
        }
        guard capturing else { return "stopped" }
        var line = activity()
        if keeper.steady { line += ", steady 1/s trial" }
        line += ", \(counts.kept) frames kept, \(counts.segmentsSaved) segments saved"
        if counts.localOnlySegmentsSaved > 0 {
            line += ", \(counts.localOnlySegmentsSaved) kept on this Mac only"
        }
        if let skipping = privacySkip.note(now: now()) {
            line += ", \(skipping)"
        }
        if let leftOut = await source.leftOutNote() {
            line += ", \(leftOut)"
        }
        let behind = ledger.snapshot.drops[.savingBehind] ?? 0
        if behind > 0 {
            line += ", \(behind) frames dropped because saving fell behind"
        }
        line += videoGap.summary
        guard let failure = encoderFailure() ?? lastFailure else { return line }
        return line + ", last failure: \(failure)"
    }

    public func discardBuffered() async {
        liveCoverage?.forgetStops()
        if let request = savedControl?().discardBuffersRequestedAt { answeredDelete = request }
        bufferDiscards += 1
        deletes += 1
        discardedUntil = .now
        recentFrames?.forgetAll()
        discardOpenSegments()
        keeper.reset()
        await savesFinished()
    }

    public func statusDetails() async -> [String] {
        let snapshot = ledger.snapshot
        guard capturing || snapshot.received > 0 else {
            guard let counts = snapshot.surveyCounts, counts.enumerations > 0 else { return [] }
            return [counts.line]
        }
        guard let steady = await steadyLine() else { return snapshot.lines }
        return snapshot.lines + [steady]
    }

    func problemLine() -> String? {
        problem ?? videoGap.hold?.message ?? lastFailure ?? leftAfterDelete
    }

    public func frameCounts() -> FrameCounts {
        counts
    }
}
