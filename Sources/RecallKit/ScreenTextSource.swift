import Foundation
import RecallCore
import RecallScreen
import os

public actor ScreenTextSource: CaptureSource {
    public enum Report: Sendable {
        case captured(CaptureOutcome, momentCount: Int)
        case paused
        case needsPermission
        case failed(String)
    }

    public nonisolated let name = "Screen text"
    public static let restAfter = UserInput.restAfter
    public static let restingInterval: TimeInterval = 10

    private let pipeline: CapturePipeline
    private let interval: TimeInterval
    private let isTrusted: @Sendable () -> Bool
    private let isAway: @Sendable () -> Bool
    private let isPaused: @Sendable () -> Bool
    private let secondsSinceInput: @Sendable () -> TimeInterval
    private let onReport: @Sendable (Report) -> Void
    private nonisolated let discards: OSAllocatedUnfairLock<Int>
    private var task: Task<Void, Never>?
    private var paused = false
    private var lastDiscard: Date?
    private var momentCount = 0
    private var ocrMoments = 0
    private var lastLine = "starting"

    public init(
        pipeline: sending CapturePipeline,
        interval: TimeInterval,
        isTrusted: @escaping @Sendable () -> Bool = { AccessibilityReader.isTrusted },
        isAway: @escaping @Sendable () -> Bool = { false },
        isPaused: @escaping @Sendable () -> Bool = { false },
        changes: SwitchChanges = .none,
        secondsSinceInput: @escaping @Sendable () -> TimeInterval = { 0 },
        onReport: @escaping @Sendable (Report) -> Void = { _ in }
    ) {
        let discards = OSAllocatedUnfairLock(initialState: 0)
        self.discards = discards
        pipeline.maySave = { !isPaused() }
        pipeline.isAway = isAway
        pipeline.changes = changes
        pipeline.discards = { discards.withLock { $0 } }
        self.pipeline = pipeline
        self.interval = interval
        self.isTrusted = isTrusted
        self.isAway = isAway
        self.isPaused = isPaused
        self.secondsSinceInput = secondsSinceInput
        self.onReport = onReport
    }

    public func start() async throws {
        pipeline.startLooking()
        do {
            momentCount = try pipeline.momentCount()
        } catch {
            pipeline.couldNotLook()
            onReport(.failed("\(error)"))
            throw error
        }
        pipeline.expectReads(every: interval)
        task?.cancel()
        task = Task { await self.runLoop() }
    }

    public func stop() async {
        task?.cancel()
        task = nil
        finishHeld()
        pipeline.stopLooking()
        pipeline.resetMerge()
        lastLine = "stopped"
    }

    public func apply(_ state: RecordingState) async {
        paused = !state.recordsScreen
        if paused { pipeline.leaveFrontPage() }
        if let request = state.discardBuffersRequestedAt, request != lastDiscard {
            lastDiscard = request
            pipeline.forgetLastSaved()
        } else if paused || (pipeline.readsPixels && !state.recordsScreenPixels) {
            finishHeld()
        }
        if paused { pipeline.stopLooking() } else { pipeline.startLooking() }
        pipeline.readsPixels = state.recordsScreenPixels
        if !state.recordsScreenPixels {
            pipeline.ocr?.reset()
        }
    }

    private func finishHeld() {
        do {
            try pipeline.finishHeld()
        } catch is CancellationError {
        } catch {
            onReport(.failed(String(describing: error)))
        }
    }

    public func statusLine() async -> String {
        lastLine
    }

    public func statusDetails() async -> [String] {
        guard let ocr = pipeline.ocr else { return ["OCR: off, the visual record is off"] }
        guard pipeline.readsPixels else {
            return ["OCR: off while the visual record is off or paused"]
        }
        let note = ocr.statusNote()
        let extra = ocr.browserCounts.map { [$0.summary] } ?? []
        guard ocrMoments > 0 else { return [note] + extra }
        return ["\(note), \(ocrMoments) \(ocrMoments == 1 ? "moment" : "moments") saved"] + extra
    }

    public nonisolated func discardBuffered() async {
        discards.withLock { $0 += 1 }
        await forgetWhatWasRead()
    }

    private func forgetWhatWasRead() {
        pipeline.forgetLastSaved()
        if let count = try? pipeline.momentCount() {
            momentCount = count
        }
    }

    @discardableResult
    public func tick() -> Report {
        let report = captureUnlessBlocked()
        lastLine = Self.line(for: report)
        onReport(report)
        return report
    }

    private func captureUnlessBlocked() -> Report {
        if paused || isPaused() || isAway() {
            finishHeld()
            pipeline.stopLooking()
            pipeline.ocr?.reset()
            return .paused
        }
        guard isTrusted() else {
            finishHeld()
            pipeline.couldNotSee()
            return .needsPermission
        }
        do {
            let outcome = try pipeline.captureOnce()
            if case .saved(let moment) = outcome {
                momentCount += 1
                if moment.source == .ocr { ocrMoments += 1 }
            }
            return .captured(outcome, momentCount: momentCount)
        } catch {
            return .failed("\(error)")
        }
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let report = tick()
            let wait = waitAfterCapture(report)
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    func waitAfterCapture(_ report: Report) -> TimeInterval {
        if pipeline.ocr?.needsFollowUp == true { return interval }
        return Self.wait(after: report, interval: interval, idleFor: secondsSinceInput())
    }

    public static func wait(after report: Report, interval: TimeInterval, idleFor: TimeInterval)
        -> TimeInterval
    {
        guard case .captured(.unchanged, _) = report, idleFor >= restAfter else { return interval }
        return max(interval, restingInterval)
    }

    public static func secondsSinceLastInput() -> TimeInterval {
        UserInput.secondsSinceLast()
    }

    private static func line(for report: Report) -> String {
        switch report {
        case .captured(_, let count): "recording, \(count) moments"
        case .paused: "paused"
        case .needsPermission: "needs Accessibility permission"
        case .failed(let message): "error: \(message)"
        }
    }
}
