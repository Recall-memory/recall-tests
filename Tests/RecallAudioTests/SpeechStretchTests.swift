import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallAudio

private struct ValueDiarizer: Diarizer {
    func prepare() async throws {}

    func speakerTurns(samples: [Float]) async throws -> [SpeakerTurn] {
        let rate = Double(AudioChunk.transcriptionSampleRate)
        var turns: [SpeakerTurn] = []
        var start = 0
        while start < samples.count {
            var end = start
            while end < samples.count, samples[end] == samples[start] {
                end += 1
            }
            if samples[start] != 0 {
                turns.append(
                    SpeakerTurn(
                        start: Double(start) / rate,
                        end: Double(end) / rate,
                        speakerID: "\(samples[start])"
                    )
                )
            }
            start = end
        }
        return turns
    }
}

private func second(_ value: Float) -> [Float] {
    [Float](repeating: value, count: AudioChunk.transcriptionSampleRate)
}

@Test func aGapBetweenChunksIsFilledWithSilence() {
    let base = Date(timeIntervalSince1970: 0)
    let first = AudioChunk(stream: .system, startedAt: base, samples: loudSecond)
    let next = AudioChunk(
        stream: .system,
        startedAt: base.addingTimeInterval(1.8),
        samples: loudSecond
    )
    var stretch = SpeechStretch(startedAt: first.startedAt)
    stretch.append(first)

    #expect(stretch.canTake(next))
    stretch.append(next)

    #expect(stretch.samples.count == 44_800)
    #expect(stretch.samples[16_000..<28_800].allSatisfy { $0 == 0 })
}

@Test func speakersAfterAGapLandOnTheRightRows() async throws {
    let database = try makeTestDatabase()
    let engine = ScriptedEngine { _ in [TranscriptSegment(start: 0, end: 1, text: "hello")] }
    let pipeline = TranscriptionPipeline(
        engine: engine,
        makeDiarizer: { _ in nil },
        makeStretchDiarizer: { _ in ValueDiarizer() },
        database: database,
        storedAudio: nil
    )
    let base = Date(timeIntervalSince1970: 0)

    for (seconds, value) in [(0.0, Float(0.3)), (1.8, Float(0.6)), (2.8, Float(0.3))] {
        let chunk = AudioChunk(
            stream: .system,
            startedAt: base.addingTimeInterval(seconds),
            samples: second(value)
        )
        try await pipeline.handle(chunk)
    }
    await pipeline.waitUntilIdle()
    await pipeline.finishStretches()

    let speakers = try database.transcripts.segments(from: .distantPast, to: .distantFuture)
        .map(\.speaker)
    try #require(speakers.count == 3)
    #expect(speakers[0] != nil)
    #expect(speakers[0] == speakers[2])
    #expect(speakers[1] != nil)
    #expect(speakers[1] != speakers[0])
}

private actor RecordingDiarizer: Diarizer {
    private(set) var heard: [[Float]] = []

    func prepare() async throws {}

    func speakerTurns(samples: [Float]) async throws -> [SpeakerTurn] {
        heard.append(samples)
        return []
    }
}

@Test func eachStretchHandsRelabellingOnlyItsOwnSamples() async throws {
    let database = try makeTestDatabase()
    let engine = ScriptedEngine { _ in [TranscriptSegment(start: 0, end: 1, text: "hello")] }
    let diarizer = RecordingDiarizer()
    let pipeline = TranscriptionPipeline(
        engine: engine,
        makeDiarizer: { _ in nil },
        makeStretchDiarizer: { _ in diarizer },
        database: database,
        storedAudio: nil
    )
    let base = Date(timeIntervalSince1970: 0)
    let parts: [(TimeInterval, Float)] = [(0, 0.1), (1, 0.2), (2, 0.3), (62, 0.4), (63, 0.5)]

    for (seconds, value) in parts {
        let chunk = AudioChunk(
            stream: .system,
            startedAt: base.addingTimeInterval(seconds),
            samples: second(value)
        )
        try await pipeline.handle(chunk)
    }
    await pipeline.waitUntilIdle()
    await pipeline.finishStretches()

    let heard = await diarizer.heard
    #expect(heard == [second(0.1) + second(0.2) + second(0.3), second(0.4) + second(0.5)])
}
