import Foundation
import RecallCore

final class OpenSegment: @unchecked Sendable {
    let displayID: UInt32
    let startedAt: Date
    let localOnly: Bool
    let savesEveryWindow: Bool
    let session: CaptureSessionID?
    let rules: RecordedRules?
    let ownWindow: UUID?
    private let ownWindows: OwnWindows
    private let coverage: CaptureCoverage?
    private let pendingKey = UUID()
    private let encoder: any VideoSegmentEncoder
    private let lock = NSLock()
    private var keptFrames: [KeptFrame] = []
    private var keptMarks: [Mark] = []
    private var blockedMarks: [SegmentEvidence.Blocked] = []
    static let maxBlockedMarks = 2_048

    private struct Mark {
        var windows: [UInt32]
        var source: SampleSource
        var apps: VisibleApps?
        var seenApps: VisibleApps?
    }
    private var busy = false
    private var cancelRequested = false
    private var encoderDone = false
    private var pendingReleased = false

    init(
        startingWith frame: ScreenFrame,
        localOnly: Bool = false,
        session: CaptureSessionID? = nil,
        rules: RecordedRules? = nil,
        coverage: CaptureCoverage? = nil,
        ownWindows: OwnWindows = .shared,
        makeEncoder: MakeVideoEncoder = makeHEVCEncoder
    ) throws {
        displayID = frame.displayID
        startedAt = frame.capturedAt
        ownWindow = frame.ownWindow
        self.ownWindows = ownWindows
        self.localOnly = localOnly
        savesEveryWindow = localOnly && Self.savesEveryWindow(frame.visibility)
        self.session = session
        self.rules = rules
        self.coverage = session == nil ? nil : coverage
        encoder = try makeEncoder(frame.width, frame.height)
    }

    var frames: [KeptFrame] { lock.withLock { keptFrames } }

    var isCancelled: Bool { lock.withLock { cancelRequested } }

    func accepts(_ frame: ScreenFrame, maxDuration: TimeInterval) -> Bool {
        let offset = frame.capturedAt.timeIntervalSince(startedAt)
        return frame.width == encoder.width && frame.height == encoder.height
            && offset >= 0 && offset < maxDuration && frame.ownWindow == ownWindow
    }

    func holdsFrames(in ranges: [ClosedRange<Date>]) -> Bool {
        if savesEveryWindow, let first = frames.first?.capturedAt {
            return ranges.contains { first <= $0.upperBound }
        }
        return framesAreTaken(in: ranges)
    }

    private func framesAreTaken(in ranges: [ClosedRange<Date>]) -> Bool {
        frames.contains { frame in ranges.contains { $0.contains(frame.capturedAt) } }
    }

    @discardableResult
    func append(_ frame: ScreenFrame) async throws -> Bool {
        let offset = frame.capturedAt.timeIntervalSince(startedAt)
        guard offset >= 0, beginWork() else { return false }
        defer { endWork() }
        guard try await encoder.append(frame.pixelBuffer, at: offset) else { return false }
        return lock.withLock {
            guard !cancelRequested else { return false }
            keptFrames.append(
                KeptFrame(
                    capturedAt: frame.capturedAt,
                    offsetMilliseconds: Int(SegmentEncoder.presentationTime(offset).value)
                )
            )
            keptMarks.append(
                Mark(
                    windows: Self.affectedWindows(frame.visibility),
                    source: frame.origin == .snapshot ? .snapshot : .stream,
                    apps: localOnly ? frame.apps : frame.shareApps,
                    seenApps: localOnly || frame.shareApps != nil ? nil : frame.seenApps
                )
            )
            if !pendingReleased, let session {
                coverage?.hold(
                    pendingKey,
                    displayID: displayID,
                    session: session,
                    from: startedAt,
                    through: frame.capturedAt
                )
            }
            return true
        }
    }

    func noteBlocked(_ reason: BlockReason, at time: Date) {
        lock.withLock {
            guard !cancelRequested, !encoderDone, time > startedAt,
                blockedMarks.count < Self.maxBlockedMarks
            else { return }
            blockedMarks.append(SegmentEvidence.Blocked(at: time, reason: reason))
        }
    }

    func releasePending() {
        lock.withLock { pendingReleased = true }
        coverage?.release(pendingKey)
    }

    func finish(at end: Date) async throws -> ClosedSegment {
        guard beginWork() else { throw CancellationError() }
        defer { endWork() }
        let frames = self.frames
        let lastFrame = frames.last?.capturedAt ?? startedAt
        let endedAt = max(shownUntil(end, lastFrame), lastFrame.addingTimeInterval(0.001))
        let movie = try await encoder.finish(at: endedAt.timeIntervalSince(startedAt))
        try lock.withLock {
            encoderDone = true
            if cancelRequested { throw CancellationError() }
        }
        let copies = ownWindow.map(ownWindows.copies) ?? []
        guard ownWindow == nil || !copies.isEmpty && !localOnly else { throw CancellationError() }
        return ClosedSegment(
            displayID: displayID,
            startedAt: startedAt,
            endedAt: endedAt,
            width: encoder.width,
            height: encoder.height,
            movie: movie,
            frames: frames,
            copies: copies
        )
    }

    static let longestLocalOnly = CoverageLimits.maxSegmentSpan - 1

    private func shownUntil(_ end: Date, _ lastFrame: Date) -> Date {
        guard let ownWindow else {
            return localOnly ? min(end, startedAt.addingTimeInterval(Self.longestLocalOnly)) : end
        }
        let seen = ownWindows.lastSaw(ownWindow, on: displayID) ?? lastFrame
        return min(end, seen.addingTimeInterval(OwnWindows.longestTail))
    }

    func evidence(endingAt end: Date? = nil) -> SegmentEvidence? {
        guard let session else { return nil }
        let restriction: FrameRestriction = localOnly ? .localOnly(.addressUnknown) : .shareable
        let blocked = lock.withLock { blockedMarks }
        let kept = lock.withLock {
            zip(keptFrames, keptMarks).map { frame, mark in
                SegmentEvidence.Kept(
                    frame: frame,
                    source: mark.source,
                    restriction: restriction,
                    affectedWindows: localOnly ? mark.windows : [],
                    apps: mark.apps,
                    seenApps: mark.seenApps
                )
            }
        }
        var evidence = SegmentEvidence.kept(
            session: session,
            frames: kept,
            blocked: blocked,
            endingAt: end
        )
        if !localOnly {
            evidence.attribution = .captureFilter
            evidence.rules = rules
        }
        return evidence
    }

    static func savesEveryWindow(_ visibility: CaptureVisibility) -> Bool {
        guard case .localOnly(let windowIDs) = visibility else { return false }
        return windowIDs.contains(CaptureVisibility.noWindow)
    }

    private static func affectedWindows(_ visibility: CaptureVisibility) -> [UInt32] {
        guard case .localOnly(let windowIDs) = visibility else { return [] }
        return Array(windowIDs.sorted().prefix(CoverageLimits.maxAffectedWindows))
    }

    func cancel() {
        releasePending()
        lock.withLock {
            cancelRequested = true
            if !busy { cancelEncoderLocked() }
        }
    }

    private func beginWork() -> Bool {
        lock.withLock {
            guard !cancelRequested, !encoderDone else { return false }
            busy = true
            return true
        }
    }

    private func endWork() {
        lock.withLock {
            busy = false
            if cancelRequested { cancelEncoderLocked() }
        }
    }

    private func cancelEncoderLocked() {
        guard !encoderDone else { return }
        encoderDone = true
        encoder.cancel()
    }
}

public struct KeptFrame: Equatable, Sendable {
    public var capturedAt: Date
    public var offsetMilliseconds: Int

    public init(capturedAt: Date, offsetMilliseconds: Int) {
        self.capturedAt = capturedAt
        self.offsetMilliseconds = offsetMilliseconds
    }
}

public struct ClosedSegment: Sendable {
    public var displayID: UInt32
    public var startedAt: Date
    public var endedAt: Date
    public var width: Int
    public var height: Int
    public var movie: Data
    public var frames: [KeptFrame]
    public var copies: [UUID] = []
}
