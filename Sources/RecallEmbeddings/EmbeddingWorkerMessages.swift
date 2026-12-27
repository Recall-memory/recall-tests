import Foundation

public struct EmbeddingWorkerRequest: Codable, Equatable, Sendable {
    public var text: String?
    public var purpose: EmbeddingPurpose?

    public static let prepare = EmbeddingWorkerRequest(text: nil, purpose: nil)

    public static func embed(_ text: String, as purpose: EmbeddingPurpose) -> Self {
        EmbeddingWorkerRequest(text: text, purpose: purpose)
    }
}

public struct EmbeddingWorkerReply: Codable, Equatable, Sendable {
    public var ready: Bool?
    public var vector: [Float]?
    public var error: String?

    public static let isReady = EmbeddingWorkerReply(ready: true)

    public static func vector(_ numbers: [Float]) -> Self {
        EmbeddingWorkerReply(vector: numbers)
    }

    public static func failed(_ message: String) -> Self {
        EmbeddingWorkerReply(error: message)
    }
}

enum EmbeddingWorkerLine {
    static func encode<Message: Encodable>(_ message: Message) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(message), as: UTF8.self)
            .replacingOccurrences(of: "\u{85}", with: "\\u0085", options: .literal)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028", options: .literal)
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029", options: .literal)
    }

    static func decode<Message: Decodable>(_ type: Message.Type, from line: String) throws
        -> Message
    {
        try JSONDecoder().decode(type, from: Data(line.utf8))
    }
}
