import CoreVideo
import Foundation
import RecallCore

public protocol FrameSource: AnyObject, Sendable {
    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws

    func stop() async

    func leftOutNote() async -> String?

    func steadyCounts() async -> SteadyCounts?
}

extension FrameSource {
    public func leftOutNote() async -> String? { nil }

    public func steadyCounts() async -> SteadyCounts? { nil }
}

public enum FrameOrigin: String, Sendable {
    case stream, snapshot
}

struct ArrivalBlock: Equatable, Sendable {
    var isBlocked: @Sendable () -> Bool = { false }

    static func == (_: ArrivalBlock, _: ArrivalBlock) -> Bool { true }
}

public struct FrameSourceSettings: Equatable, Sendable {
    public var resolutionScale: Double
    public var maxFramesPerSecond: Double
    public var exclusions: ExclusionList
    public var ledger: FrameLedger
    public var trial: VisualTrial
    var arrival = ArrivalBlock()
    var missed: MissedPictures?

    public init(
        resolutionScale: Double,
        maxFramesPerSecond: Double,
        exclusions: ExclusionList,
        ledger: FrameLedger = FrameLedger(),
        trial: VisualTrial = .off
    ) {
        self.resolutionScale = resolutionScale
        self.maxFramesPerSecond = maxFramesPerSecond
        self.exclusions = exclusions
        self.ledger = ledger
        self.trial = trial
    }
}

public struct FilterInEffect: Equatable, Sendable {
    public var includedProcessIDs: Set<Int32>
    public var exceptedWindowIDs: Set<UInt32>
    var ownWindowIDs: Set<UInt32> = []

    public init(includedProcessIDs: Set<Int32>, exceptedWindowIDs: Set<UInt32>) {
        self.includedProcessIDs = includedProcessIDs
        self.exceptedWindowIDs = exceptedWindowIDs
    }

    init(_ plan: CaptureFilterPlan) {
        self.init(
            includedProcessIDs: plan.includedProcessIDs,
            exceptedWindowIDs: plan.exceptedWindowIDs
        )
        ownWindowIDs = Set(plan.ownWindows.keys)
    }

    init(onlyOwnWindow windowID: UInt32) {
        self.init(includedProcessIDs: [], exceptedWindowIDs: [])
        ownWindowIDs = [windowID]
    }

    public func hides(windowID: UInt32, processID: Int32) -> Bool {
        if ownWindowIDs.contains(windowID) { return false }
        return !includedProcessIDs.contains(processID) || exceptedWindowIDs.contains(windowID)
    }
}

public struct ScreenFrame: @unchecked Sendable {
    public var pixelBuffer: CVPixelBuffer
    public var capturedAt: Date
    public var displayID: UInt32
    public var heldAt: ContinuousClock.Instant
    public var filter: FilterInEffect?
    public var origin: FrameOrigin
    public var visibility: CaptureVisibility = .eligible
    public var apps: VisibleApps?
    public var shareApps: VisibleApps?
    public var seenApps: VisibleApps?
    var arrivedFront: FrontWindowStamp?
    var front: FrameFront?
    var ownWindow: UUID?
    var seenProcessIDs: Set<Int32> = []
    var seenInWindows: Set<String> = []
    var sight = Sight.something
    var shownProcessIDs: Set<Int32> = []
    var hasDrawnTime = true
    var drawnAt: ContinuousClock.Instant?
    public var fillTicket: FillTicket?

    public init(
        pixelBuffer: CVPixelBuffer,
        capturedAt: Date,
        displayID: UInt32,
        heldAt: ContinuousClock.Instant = .now,
        origin: FrameOrigin = .stream
    ) {
        self.pixelBuffer = pixelBuffer
        self.capturedAt = capturedAt
        self.displayID = displayID
        self.heldAt = heldAt
        self.origin = origin
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }

    var hasNothingToSee: Bool {
        switch sight {
        case .something: false
        case .unsure: PixelBuffers.isBlack(pixelBuffer)
        case .nothing: true
        }
    }
}

public enum FrameSourceError: Error, Equatable, CustomStringConvertible {
    case permissionMissing
    case noDisplays
    case notAnswering

    public var description: String {
        switch self {
        case .permissionMissing: "needs Screen Recording permission"
        case .noDisplays: "no displays found"
        case .notAnswering: "macOS stopped answering"
        }
    }
}
