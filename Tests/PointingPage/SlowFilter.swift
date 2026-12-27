import Foundation
import ObjectiveC
import ScreenCaptureKit

final class SlowFilter: @unchecked Sendable {
    static let shared = SlowFilter()
    typealias Answer = @convention(block) (NSError?) -> Void
    typealias Original =
        @convention(c) (AnyObject, Selector, AnyObject, @escaping Answer) -> Void

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "slow-filter", attributes: .concurrent)
    private var total: [Double] = []
    private var system: [Double] = []
    private var asked = 0
    private var failed = 0

    var seen: (asked: Int, failed: Int, total: [Double], system: [Double]) {
        lock.withLock { (asked: asked, failed: failed, total: total, system: system) }
    }

    func install(seconds: Double, early: Bool) -> Bool {
        let selector = NSSelectorFromString("updateContentFilter:completionHandler:")
        guard let method = class_getInstanceMethod(SCStream.self, selector) else { return false }
        nonisolated(unsafe) let original = unsafeBitCast(
            method_getImplementation(method), to: Original.self
        )
        let headStart = early || seconds <= 0 ? 0 : max(0, seconds - 0.3)
        let replacement: @convention(block) (AnyObject, AnyObject, AnyObject?) -> Void = {
            stream, filter, handler in
            nonisolated(unsafe) let stream = stream
            nonisolated(unsafe) let filter = filter
            nonisolated(unsafe) let kept = (handler as? NSObject).map { $0.copy() as AnyObject }
            let began = Date()
            self.lock.withLock { self.asked += 1 }
            self.queue.asyncAfter(deadline: .now() + headStart) {
                let sent = Date()
                original(stream, selector, filter) { error in
                    let took = Date().timeIntervalSince(sent)
                    nonisolated(unsafe) let error = error
                    let left = max(0, seconds - Date().timeIntervalSince(began))
                    self.queue.asyncAfter(deadline: .now() + left) {
                        self.lock.withLock {
                            self.system.append(took)
                            self.total.append(Date().timeIntervalSince(began))
                            if error != nil { self.failed += 1 }
                        }
                        if let kept { unsafeBitCast(kept, to: Answer.self)(error) }
                    }
                }
            }
        }
        method_setImplementation(
            method, imp_implementationWithBlock(unsafeBitCast(replacement, to: AnyObject.self))
        )
        return true
    }
}
