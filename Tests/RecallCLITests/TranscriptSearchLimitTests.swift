import Testing

@testable import RecallCLI

@Test func transcriptSearchRejectsALimitBelowOne() throws {
    #expect(try TranscriptSearchCommand.parse(["invoice", "--limit", "1"]).limit == 1)
    #expect(throws: (any Error).self) {
        try TranscriptSearchCommand.parse(["invoice", "--limit", "0"])
    }
    #expect(throws: (any Error).self) {
        try TranscriptSearchCommand.parse(["invoice", "--limit=-1"])
    }
}
