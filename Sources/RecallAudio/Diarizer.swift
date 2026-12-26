import Foundation

public struct SpeakerTurn: Equatable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var speakerID: String

    public init(start: TimeInterval, end: TimeInterval, speakerID: String) {
        self.start = start
        self.end = end
        self.speakerID = speakerID
    }
}

public protocol Diarizer: Sendable {
    func prepare() async throws

    func speakerTurns(samples: [Float]) async throws -> [SpeakerTurn]
}
