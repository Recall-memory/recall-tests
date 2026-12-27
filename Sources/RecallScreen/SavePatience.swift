import Foundation

final class SavePatience: @unchecked Sendable {
    private let lock = NSLock()
    private var capturing = false
    private var discards = 0

    func capture(_ isOn: Bool) { lock.withLock { capturing = isOn } }

    func discarded() { lock.withLock { discards += 1 } }

    func ticket() -> @Sendable () -> Bool {
        let before = lock.withLock { discards }
        return { [self] in lock.withLock { capturing && discards == before } }
    }
}
