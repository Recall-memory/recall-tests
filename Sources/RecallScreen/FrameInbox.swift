import CoreGraphics
import CoreVideo
import Foundation

final class FrameInbox: @unchecked Sendable {
    static let fewestFrames = 16
    static let maxWaitingBytes = 256 * 1_024 * 1_024

    private typealias Reader = CheckedContinuation<CheckedFrame?, Never>

    let capacity: Int
    private let maxBytes: Int
    private let ledger: FrameLedger?
    private let lock = NSLock()
    private var waiting: [(frame: CheckedFrame, bytes: Int)] = []
    private var waitingBytes = 0
    private var readers: [Reader] = []
    private var finished = false
    private var drops = 0

    init(capacity: Int, maxBytes: Int = FrameInbox.maxWaitingBytes, ledger: FrameLedger? = nil) {
        self.capacity = max(1, capacity)
        self.maxBytes = max(0, maxBytes)
        self.ledger = ledger
    }

    static func capacity(
        maxFramesPerSecond: Double,
        displays: Int,
        longestHold: TimeInterval = HeldFrames.longestHold
    ) -> Int {
        max(
            fewestFrames,
            HeldFrames.capacity(
                maxFramesPerSecond: maxFramesPerSecond,
                displays: displays,
                longestHold: longestHold
            )
        )
    }

    static func activeDisplays() -> Int {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success else { return 1 }
        return max(1, Int(count))
    }

    var dropped: Int { lock.withLock { drops } }

    var hasWaitingReader: Bool { lock.withLock { !readers.isEmpty } }

    var frames: AsyncStream<CheckedFrame> {
        AsyncStream(
            unfolding: { await self.next() },
            onCancel: { self.close(discarding: true) }
        )
    }

    private func next() async -> CheckedFrame? {
        await withCheckedContinuation { reader in
            lock.withLock {
                if !waiting.isEmpty {
                    let next = waiting.removeFirst()
                    waitingBytes -= next.bytes
                    reader.resume(returning: next.frame)
                } else if finished {
                    reader.resume(returning: nil)
                } else {
                    readers.append(reader)
                }
            }
        }
    }

    func put(_ frame: CheckedFrame) {
        let bytes = CVPixelBufferGetDataSize(frame.frame.pixelBuffer)
        let (reader, removed) = lock.withLock { () -> (Reader?, Int) in
            guard !finished else { return (nil, 0) }
            if !readers.isEmpty { return (readers.removeFirst(), 0) }

            var removed = 0
            while removed < waiting.count
                && (waiting.count - removed >= capacity || waitingBytes > maxBytes - bytes)
            {
                waitingBytes -= waiting[removed].bytes
                removed += 1
            }
            waiting.removeFirst(removed)
            drops += removed
            waiting.append((frame, bytes))
            waitingBytes += bytes
            return (nil, removed)
        }
        reader?.resume(returning: frame)
        if removed > 0 { ledger?.dropped(.savingBehind, count: removed) }
    }

    func finish() {
        close(discarding: false)
    }

    private func close(discarding: Bool) {
        let pending = lock.withLock {
            finished = true
            if discarding {
                waiting.removeAll()
                waitingBytes = 0
            }
            defer { readers.removeAll() }
            return readers
        }
        for reader in pending { reader.resume(returning: nil) }
    }
}
