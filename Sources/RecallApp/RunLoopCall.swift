import AppKit

enum RunLoopCall {
    static func soon(on runLoop: RunLoop = .main, _ work: @escaping @Sendable () -> Void) {
        runLoop.perform(inModes: [.common], block: work)
        CFRunLoopWakeUp(runLoop.getCFRunLoop())
    }

    @MainActor
    static func afterMessage(_ work: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard NSApp.modalWindow != nil else { return false }
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated(work) }
        return true
    }

    @MainActor
    static func answer<Answer: Sendable>(
        _ question: @escaping @MainActor () -> Answer
    ) async -> Answer {
        await withCheckedContinuation { continuation in
            soon { MainActor.assumeIsolated { continuation.resume(returning: question()) } }
        }
    }
}
