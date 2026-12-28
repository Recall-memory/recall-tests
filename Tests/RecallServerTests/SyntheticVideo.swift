import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import os

@testable import RecallScreen

final class VideoTurns: Sendable {
    static let shared = VideoTurns(limit: 4)

    private struct State {
        var free: Int
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(limit: Int) {
        state = OSAllocatedUnfairLock(initialState: State(free: limit))
    }

    func begin() async {
        await withCheckedContinuation { turn in
            let isFree = state.withLock { state in
                guard state.free > 0 else {
                    state.waiting.append(turn)
                    return false
                }
                state.free -= 1
                return true
            }
            if isFree { turn.resume() }
        }
    }

    func end() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty else {
                state.free += 1
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}

enum SyntheticVideo {
    @discardableResult
    static func record(
        database: RecallDatabase,
        mediaFiles: LazyMediaFiles,
        dataDirectory: URL,
        start: Date,
        displayID: UInt32 = 1,
        count: Int = 4,
        spacing: TimeInterval = 2,
        width: Int = 320,
        height: Int = 192
    ) async -> [Date] {
        await VideoTurns.shared.begin()
        defer { VideoTurns.shared.end() }
        let context = CaptureContext(
            config: RecallConfig(dataDirectory: dataDirectory),
            hardware: .heavy,
            database: database,
            mediaFiles: mediaFiles
        )
        let recorder = FrameRecorder(
            context: context,
            source: SilentFrameSource(),
            frontWindow: NoFrontWindowCheck()
        )
        var times: [Date] = []
        for index in 0..<count {
            let time = start.addingTimeInterval(Double(index) * spacing)
            let step = width / 6
            let frame = squareFrame(
                x: step / 4 + (index % 5) * step,
                side: height / 2,
                at: time,
                displayID: displayID,
                width: width,
                height: height
            )
            guard let frame else { continue }
            await recorder.handle(CheckedFrame(frame: frame, blockedBy: nil))
            times.append(time)
        }
        await recorder.saveOpenSegments(endingAt: start.addingTimeInterval(Double(count) * spacing))
        return times
    }

    private static func squareFrame(
        x: Int,
        side: Int,
        at time: Date,
        displayID: UInt32,
        width: Int,
        height: Int
    ) -> ScreenFrame? {
        let buffer = PixelBuffers.make(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: x, y: height / 4, width: side, height: side))
        }
        return buffer.map { ScreenFrame(pixelBuffer: $0, capturedAt: time, displayID: displayID) }
    }
}

final class SilentFrameSource: FrameSource {
    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {}
    func stop() async {}
}
