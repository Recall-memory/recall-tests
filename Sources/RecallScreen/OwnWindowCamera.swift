import CoreVideo
import Foundation
import RecallCore

struct OwnWindowPicture: @unchecked Sendable {
    var pixelBuffer: CVPixelBuffer
    var displayID: UInt32
    var capturedAt = Date()
    var drawnAt = ContinuousClock.now
}

final class OwnWindowCamera: @unchecked Sendable {
    typealias Take = @Sendable (UInt32, @escaping @Sendable () -> Bool) async -> OwnWindowPicture?

    static let spacing: Duration = .milliseconds(500)
    static let interval: Duration = .seconds(1)
    static let nap: Duration = .milliseconds(50)
    static let retry: Duration = .milliseconds(100)
    static let idle: Duration = .milliseconds(250)
    static let longest: Duration = .seconds(10)

    private struct Last {
        var approval: OwnWindows.Approved?
        var asked: ContinuousClock.Instant?
        var drawn: ContinuousClock.Instant?
        var token: UUID?
        var thumbnail: LumaThumbnail?
    }

    private let windows: OwnWindows
    private let take: Take
    private let isBlocked: @Sendable () -> Bool
    private let isIdle: @Sendable () -> Bool
    private let deliver: @Sendable (ScreenFrame) -> Void
    private let deadline = CaptureDeadline()
    private let lock = NSLock()
    private var worker: Task<Void, Never>?
    private var isStopped = false

    init(
        windows: OwnWindows,
        isBlocked: @escaping @Sendable () -> Bool = { false },
        isIdle: @escaping @Sendable () -> Bool = { false },
        take: @escaping Take,
        deliver: @escaping @Sendable (ScreenFrame) -> Void
    ) {
        self.windows = windows
        self.isBlocked = isBlocked
        self.isIdle = isIdle
        self.take = take
        self.deliver = deliver
    }

    func look() {
        lock.withLock {
            guard !isStopped, worker == nil, windows.approved() != nil else { return }
            worker = Task { [weak self] in await self?.work() }
        }
    }

    func stop() {
        lock.withLock {
            isStopped = true
            worker?.cancel()
            worker = nil
        }
    }

    private func isFinished() -> Bool {
        lock.withLock {
            guard !isStopped else { return true }
            guard windows.approved() == nil else { return false }
            worker = nil
            return true
        }
    }

    private func work() async {
        var last = Last()
        while !Task.isCancelled {
            guard let shown = windows.approved() else {
                if isFinished() { return }
                continue
            }
            let now = ContinuousClock.now
            let isSame = shown == last.approval
            let due = [
                last.asked.map { $0 + (isSame ? Self.interval : Self.retry) },
                last.drawn.map { $0 + Self.spacing },
            ].compactMap { $0 }.max()
            if let due, now < due {
                try? await Task.sleep(for: min(due - now, Self.nap))
                continue
            }
            if isSame, isIdle() {
                try? await Task.sleep(for: Self.idle)
                continue
            }
            await picture(of: shown, asked: now, last: &last)
        }
    }

    private func picture(
        of shown: OwnWindows.Approved,
        asked: ContinuousClock.Instant,
        last: inout Last
    ) async {
        last.approval = shown
        last.asked = asked
        let (take, windows, isBlocked) = (take, windows, isBlocked)
        let isCurrent: @Sendable () -> Bool = { windows.approved() == shown && !isBlocked() }
        guard isCurrent(),
            let taken = try? await deadline.run(
                within: Self.longest,
                { await take(shown.windowID, isCurrent) }
            ), isCurrent()
        else { return }
        last.drawn = taken.drawnAt
        let thumbnail = LumaThumbnail(pixelBuffer: taken.pixelBuffer)
        if last.token == shown.token, let before = last.thumbnail, let thumbnail,
            thumbnail.changedFraction(
                comparedTo: before,
                level: FrameKeeper.defaultChangeLevel
            ) < FrameKeeper.defaultMinChangedFraction
        {
            return
        }
        guard lock.withLock({ !isStopped }) else { return }
        last.token = shown.token
        last.thumbnail = thumbnail
        var frame = ScreenFrame(
            pixelBuffer: taken.pixelBuffer,
            capturedAt: taken.capturedAt,
            displayID: taken.displayID,
            heldAt: taken.drawnAt,
            origin: .snapshot
        )
        frame.filter = FilterInEffect(onlyOwnWindow: shown.windowID)
        frame.ownWindow = shown.token
        frame.apps = VisibleApps(bundleIDs: [OwnApp.bundleID], browserWindows: 0)
        frame.shareApps = shown.isProven ? frame.apps : nil
        frame.seenApps = shown.isProven ? nil : frame.apps
        deliver(frame)
    }
}

final class OwnWindowPictures: @unchecked Sendable {
    static let most = 16

    private let lock = NSLock()
    private var waiting: [ScreenFrame] = []

    var count: Int { lock.withLock { waiting.count } }

    func add(_ frame: ScreenFrame) -> Bool {
        lock.withLock {
            waiting.append(frame)
            guard waiting.count > Self.most else { return true }
            waiting.removeFirst()
            return false
        }
    }

    func take(upTo time: ContinuousClock.Instant) -> [ScreenFrame] {
        lock.withLock {
            let ready = waiting.filter { $0.heldAt <= time }
            waiting.removeAll { $0.heldAt <= time }
            return ready
        }
    }

    func reset() { lock.withLock { waiting = [] } }
}
