import Foundation
import RecallKit
import Testing

@testable import RecallCLI

@Test func theClaudeLineSaysWhenNothingHasConnected() {
    #expect(ClaudeStatusLine.text(for: nil).contains("never connected"))
    #expect(ClaudeStatusLine.text(for: nil).contains("AI Apps on This Mac"))
}

@Test func theClaudeLineNamesTheClientAndWhetherItAsked() {
    let connected = Date(timeIntervalSince1970: 1_800_000_000)
    let waiting = ClaudeStatus(client: "claude-code", connectedAt: connected)
    let asked = ClaudeStatus(
        client: "claude-code",
        connectedAt: connected,
        lastCallAt: connected.addingTimeInterval(60)
    )

    #expect(ClaudeStatusLine.text(for: waiting).contains("claude-code connected"))
    #expect(ClaudeStatusLine.text(for: waiting).hasSuffix("has not asked yet"))
    #expect(ClaudeStatusLine.text(for: asked).contains("last asked"))
}

@Test func theReceiptLinesSplitTodayByTool() {
    let now = Date()
    var status = ClaudeStatus(client: "claude-code", connectedAt: now)
    status.record(tool: "search", bytes: 2_000, at: now)
    status.record(tool: "get_current_context", bytes: 1_000, at: now)

    #expect(
        ClaudeStatusLine.receiptLines(for: status, now: now) == [
            "AI apps asked 2 times today, about 750 tokens",
            "  get_current_context: 1 call, 1000 bytes",
            "  search: 1 call, 2000 bytes",
        ]
    )
    #expect(ClaudeStatusLine.receiptLines(for: nil, now: now).isEmpty)
}

@Test func statusTakesTheClaudeFlag() throws {
    #expect(try StatusCommand.parse(["--claude"]).claude)
    #expect(try !StatusCommand.parse([]).claude)
}
