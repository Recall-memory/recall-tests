import Foundation

public struct ClaudeStatus: Codable, Equatable, Sendable {
    public var client: String
    public var connectedAt: Date
    public var lastCallAt: Date?
    public var receipt: CallReceipt?

    public init(
        client: String,
        connectedAt: Date,
        lastCallAt: Date? = nil,
        receipt: CallReceipt? = nil
    ) {
        self.client = client
        self.connectedAt = connectedAt
        self.lastCallAt = lastCallAt
        self.receipt = receipt
    }

    public mutating func record(
        tool: String,
        bytes: Int,
        at time: Date,
        calendar: Calendar = .current
    ) {
        lastCallAt = time
        let day = calendar.startOfDay(for: time)
        if receipt?.day != day {
            receipt = CallReceipt(day: day)
        }
        receipt?.tools[tool, default: ToolTally()].add(bytes: bytes)
    }

    public func receiptToday(now: Date, calendar: Calendar = .current) -> CallReceipt? {
        guard let receipt, receipt.day == calendar.startOfDay(for: now) else { return nil }
        return receipt
    }

    public static let unknownClient = "an unnamed assistant"
    static let maxClientLength = 80

    public static func clientName(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }
        let name = String(String.UnicodeScalarView(scalars.prefix(maxClientLength)))
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? unknownClient : name
    }
}

public struct ToolTally: Codable, Equatable, Sendable {
    public var calls: Int
    public var bytes: Int

    public init(calls: Int = 0, bytes: Int = 0) {
        self.calls = calls
        self.bytes = bytes
    }

    mutating func add(bytes: Int) {
        calls += 1
        self.bytes += bytes
    }
}

public struct CallReceipt: Codable, Equatable, Sendable {
    public var day: Date
    public var tools: [String: ToolTally]

    public init(day: Date, tools: [String: ToolTally] = [:]) {
        self.day = day
        self.tools = tools
    }

    public var calls: Int { tools.values.reduce(0) { $0 + $1.calls } }
    public var bytes: Int { tools.values.reduce(0) { $0 + $1.bytes } }

    public var line: String {
        let times = calls == 1 ? "1 time" : "\(calls) times"
        return "AI apps asked \(times) today, about \(Self.tokens(bytes)) tokens"
    }

    static func tokens(_ bytes: Int) -> String {
        let tokens = bytes / 4
        guard tokens >= 1000 else { return "\(tokens)" }
        return String(format: "%.1fk", Double(tokens) / 1000)
    }
}

public enum ClaudeStatusFile {
    public static let fileName = "claude-status.json"

    public static func url(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(fileName)
    }

    package static func encoded(_ status: ClaudeStatus) throws -> Data {
        try AppStatusFile.encoded(status)
    }

    public static func write(_ status: ClaudeStatus, in dataDirectory: URL) throws {
        try AppStatusFile.writeJSON(status, to: url(in: dataDirectory))
    }

    public static func read(in dataDirectory: URL) throws -> ClaudeStatus? {
        try AppStatusFile.readJSON(ClaudeStatus.self, from: url(in: dataDirectory))
    }
}
