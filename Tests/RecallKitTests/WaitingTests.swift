import Foundation
import Testing

@testable import RecallProcessTestSupport

@Test func aWaitThatRunsOutFailsAndNamesItsPlace() async throws {
    let error = await #expect(throws: RecallProcessTestSupport.WaitRanOut.self) {
        try await waitUntil(
            "the made-up answer",
            givingUpAfter: .zero,
            isolation: nil,
            place: "Example.swift:7"
        ) { false }
    }
    let text = "Gave up at Example.swift:7: still waiting for the made-up answer after 0 seconds"
    #expect(error?.description == text)
}

@Test func aWaitLooksOnceMoreWhenItsTimeIsUp() async throws {
    try await waitUntil("a late answer", givingUpAfter: .zero, isolation: nil, place: "") { true }
}

@Test func aWaitPassesOnTheErrorOfItsCondition() async throws {
    await #expect(throws: CocoaError.self) {
        try await waitUntil { throw CocoaError(.fileReadUnknown) }
    }
}

@MainActor @Test func aWaitReadsTheStateOfItsActor() async throws {
    var asked = 0
    try await waitUntil {
        asked += 1
        return asked == 3
    }
    #expect(asked == 3)
    #expect(try await !staysFalse(for: .zero) { asked == 3 })
    #expect(try await staysFalse(for: .zero) { asked == 4 })
}

@Test func noWaitIsShorterThanAMinute() {
    #expect(longestWait >= 60)
}
