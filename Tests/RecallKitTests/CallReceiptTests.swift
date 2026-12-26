import Foundation
import RecallKit
import Testing

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
    return calendar
}()

private let morning = Date(timeIntervalSince1970: 1_800_000_000)

@Test func theReceiptCountsCallsAndBytesPerTool() {
    var status = ClaudeStatus(client: "claude-code", connectedAt: morning)
    status.record(tool: "get_current_context", bytes: 1_800, at: morning, calendar: utc)
    status.record(tool: "search", bytes: 2_000, at: morning, calendar: utc)
    status.record(tool: "search", bytes: 1_400, at: morning, calendar: utc)

    let receipt = status.receiptToday(now: morning, calendar: utc)
    #expect(receipt?.tools["search"] == ToolTally(calls: 2, bytes: 3_400))
    #expect(receipt?.tools["get_current_context"] == ToolTally(calls: 1, bytes: 1_800))
    #expect(receipt?.line == "AI apps asked 3 times today, about 1.3k tokens")
    #expect(status.lastCallAt == morning)
}

@Test func aSmallReceiptSaysOneTimeAndExactTokens() {
    let receipt = CallReceipt(day: morning, tools: ["search": ToolTally(calls: 1, bytes: 400)])
    #expect(receipt.line == "AI apps asked 1 time today, about 100 tokens")
}

@Test func theReceiptStartsOverEachDay() {
    let nextDay = morning.addingTimeInterval(86_400)
    var status = ClaudeStatus(client: "claude-code", connectedAt: morning)
    status.record(tool: "search", bytes: 500, at: morning, calendar: utc)

    #expect(status.receiptToday(now: nextDay, calendar: utc) == nil)
    status.record(tool: "search", bytes: 300, at: nextDay, calendar: utc)
    let receipt = status.receiptToday(now: nextDay, calendar: utc)
    #expect(receipt?.tools == ["search": ToolTally(calls: 1, bytes: 300)])
}

@Test func aStatusFileFromBeforeTheReceiptStillReads() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-receipt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let old = #"{"client":"claude-code","connectedAt":"2027-01-15T08:00:00Z"}"#
    try Data(old.utf8).write(to: ClaudeStatusFile.url(in: folder))

    let status = try #require(try ClaudeStatusFile.read(in: folder))
    #expect(status.client == "claude-code")
    #expect(status.receipt == nil)
}
