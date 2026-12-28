import CoreVideo
import Foundation
import RecallCore

final class HeldFrames: @unchecked Sendable {
    static let longestHold: TimeInterval = 10
    static let longestHoldForEveryWindow: TimeInterval = 45
    static let maxBytes = 256 * 1_024 * 1_024

    private let lock = NSLock()
    private var hold: FrameHold<ScreenFrame>
    private let ledger: FrameLedger
    private let presence: AppPresence?

    init(
        maxFramesPerSecond: Double,
        displays: Int = 1,
        ledger: FrameLedger = FrameLedger(),
        presence: AppPresence? = nil,
        longestHold: TimeInterval = HeldFrames.longestHold
    ) {
        self.presence = presence
        hold = FrameHold(
            maxItems: Self.capacity(
                maxFramesPerSecond: maxFramesPerSecond,
                displays: displays,
                longestHold: longestHold
            ),
            maxBytes: Self.maxBytes
        )
        self.ledger = ledger
    }

    static func longestHold(for trial: VisualTrial) -> TimeInterval {
        trial.saveEveryWindow ? longestHoldForEveryWindow : longestHold
    }

    static func capacity(
        maxFramesPerSecond: Double,
        displays: Int,
        longestHold: TimeInterval = HeldFrames.longestHold
    ) -> Int {
        let perDisplay = Int((longestHold * maxFramesPerSecond).rounded(.up)) + 1
        return perDisplay * max(1, displays)
    }

    var dropped: Int { lock.withLock { hold.dropped } }

    var count: Int { lock.withLock { hold.count } }

    func isReady(for displayID: UInt32, at time: ContinuousClock.Instant) -> Bool {
        lock.withLock {
            hold.accepts(from: time) && !hold.holds { $0.displayID == displayID }
        }
    }

    @discardableResult
    func add(_ frame: ScreenFrame) -> Bool {
        guard let copy = PixelBuffers.copy(frame.pixelBuffer) else {
            ledger.dropped(.copyFailed)
            return false
        }
        var held = frame
        held.pixelBuffer = copy
        let bytes = CVPixelBufferGetDataSize(copy)
        let pixelsFrom = frame.fillTicket?.requestedAt
        let kept = tracking {
            $0.add(held, capturedAt: frame.heldAt, pixelsFrom: pixelsFrom, bytes: bytes)
        }
        if kept { ledger.held() }
        return kept
    }

    func windowAppeared(at time: ContinuousClock.Instant) {
        tracking { $0.windowAppeared(at: time) }
    }

    func surveyFinished(
        startedAt: ContinuousClock.Instant,
        appliedAt: ContinuousClock.Instant?,
        tightened: Bool,
        unless mayNotShow: ((ScreenFrame) -> Bool)? = nil
    ) -> [ScreenFrame] {
        let released = tracking {
            if let mayNotShow {
                $0.drop(because: .filterChanging) { $0.heldAt <= startedAt && mayNotShow($0) }
            }
            return $0.surveyFinished(
                startedAt: startedAt,
                appliedAt: appliedAt,
                tightened: tightened
            )
        }
        ledger.released(released.count)
        guard let presence else { return released }
        let judged = released.map(presence.judged)
        ledger.judged(judged.map(\.refusal))
        return judged.map(\.frame)
    }

    func dropAll(because reason: FrameDrop) {
        tracking { $0.dropAll(because: reason) }
    }

    func reset() {
        lock.withLock { hold.reset() }
    }

    private func tracking<Result>(_ work: (inout FrameHold<ScreenFrame>) -> Result) -> Result {
        let (result, drops) = lock.withLock {
            let before = hold.drops
            let result = work(&hold)
            let added = hold.drops.reduce(into: [FrameDrop: Int]()) {
                $0[$1.key] = $1.value - (before[$1.key] ?? 0)
            }
            return (result, added)
        }
        ledger.dropped(drops)
        return result
    }
}
