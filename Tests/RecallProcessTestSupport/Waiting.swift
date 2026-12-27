import Foundation

public struct WaitRanOut: Error, CustomStringConvertible {
    public let what: String
    public let seconds: Int
    public let place: String

    public var description: String {
        "Gave up at \(place): still waiting for \(what) after \(seconds) seconds"
    }
}

public let longestWait = 180

public func waitUntil(
    _ what: String = "the condition",
    isolation: isolated (any Actor)? = #isolation,
    file: StaticString = #fileID,
    line: UInt = #line,
    _ condition: () async throws -> Bool
) async throws {
    try await waitUntil(
        what,
        givingUpAfter: .seconds(longestWait),
        isolation: isolation,
        place: "\(file):\(line)",
        condition
    )
}

func waitUntil(
    _ what: String,
    givingUpAfter limit: Duration,
    isolation: isolated (any Actor)?,
    place: String,
    _ condition: () async throws -> Bool
) async throws {
    let end = ContinuousClock.now + limit
    while ContinuousClock.now < end {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    if try await condition() { return }
    throw WaitRanOut(what: what, seconds: Int(limit.components.seconds), place: place)
}

public func waitOnThisThread(
    _ what: String = "the condition",
    file: StaticString = #fileID,
    line: UInt = #line,
    _ condition: () throws -> Bool
) throws {
    let end = ContinuousClock.now + .seconds(longestWait)
    while ContinuousClock.now < end {
        if try condition() { return }
        Thread.sleep(forTimeInterval: 0.01)
    }
    if try condition() { return }
    throw WaitRanOut(what: what, seconds: longestWait, place: "\(file):\(line)")
}

public func staysFalse(
    for time: Duration = .milliseconds(300),
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async throws -> Bool
) async throws -> Bool {
    let end = ContinuousClock.now + time
    repeat {
        if try await condition() { return false }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < end
    return try await !condition()
}
