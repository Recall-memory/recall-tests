import Foundation
import os

public final class LiveExclusions: Sendable {
    private struct Value: Sendable {
        var list: ExclusionList
        var version = 0
        var changes = 0
        var observers: [Observer: @Sendable () -> Void] = [:]
    }

    package typealias Observer = UUID

    private let value: OSAllocatedUnfairLock<Value>

    public init(_ list: ExclusionList) {
        value = OSAllocatedUnfairLock(initialState: Value(list: list))
    }

    public var current: ExclusionList { value.withLock { $0.list } }

    package var version: Int { value.withLock { $0.version } }

    package var versioned: (list: ExclusionList, version: Int) {
        value.withLock { ($0.list, $0.version) }
    }

    public var isChanging: Bool { value.withLock { $0.changes > 0 } }

    public func beginChange() {
        value.withLock { $0.changes += 1 }
        tellObservers()
    }

    public func endChange() { value.withLock { $0.changes = max(0, $0.changes - 1) } }

    public func replace(bundleIDs: Set<String>, hosts: [String]) {
        value.withLock {
            $0.version += 1
            $0.list.bundleIDs = bundleIDs
            $0.list.hosts = hosts
        }
        tellObservers()
    }

    public func leavePrivateWindowsOut() {
        value.withLock {
            $0.version += 1
            $0.list.recordsPrivateWindows = false
        }
        tellObservers()
    }

    package func observe(_ handler: @escaping @Sendable () -> Void) -> Observer {
        let id = Observer()
        value.withLock { $0.observers[id] = handler }
        return id
    }

    package func stopObserving(_ id: Observer) {
        value.withLock { $0.observers[id] = nil }
    }

    private func tellObservers() {
        for handler in value.withLock({ Array($0.observers.values) }) { handler() }
    }
}
