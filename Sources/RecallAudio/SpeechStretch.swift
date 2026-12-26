import Foundation
import RecallCore
import RecallStorage

struct SpeechStretch {
    static let maximumSeconds: TimeInterval = 600
    static let allowedGap: TimeInterval = 1

    let startedAt: Date
    private(set) var endedAt: Date
    private(set) var sources: [AudioSegment] = []
    private(set) var samples: [Float] = []
    var transcripts = TranscribedRows()
    private var endedBefore: Date?
    private var samplesBefore = 0

    init(startedAt: Date) {
        self.startedAt = startedAt
        self.endedAt = startedAt
    }

    func canTake(_ chunk: AudioChunk) -> Bool {
        let followsOn = abs(chunk.startedAt.timeIntervalSince(endedAt)) <= Self.allowedGap
        let isFull = endedAt.timeIntervalSince(startedAt) >= Self.maximumSeconds
        let sameStorage = sources.isEmpty == (chunk.audioSegment == nil)
        return !chunk.startsNewStretch && sameStorage && followsOn && !isFull
    }

    mutating func append(_ chunk: AudioChunk) {
        endedBefore = endedAt
        samplesBefore = samples.count
        let gap = chunk.startedAt.timeIntervalSince(endedAt)
        let gapSamples = Int((gap * Double(chunk.sampleRate)).rounded())
        if gapSamples > 0 {
            samples += [Float](repeating: 0, count: gapSamples)
        }
        if let source = chunk.audioSegment { sources.append(source) }
        samples += chunk.samples
        endedAt = chunk.endedAt
    }

    mutating func removeLast(_ source: AudioSegment.Identity) {
        guard let endedBefore, sources.last?.identity == source else { return }
        sources.removeLast()
        samples.removeSubrange(samplesBefore...)
        endedAt = endedBefore
        self.endedBefore = nil
    }
}

struct StretchRelabeler: Sendable {
    let diarizer: any Diarizer
    let stream: AudioStream
    let database: RecallDatabase

    func turns(for stretch: SpeechStretch) async throws -> [SpeakerTurn] {
        try await diarizer.prepare()
        return try await diarizer.speakerTurns(samples: stretch.samples)
    }

    func records(for stretch: SpeechStretch) throws -> [TranscriptRecord] {
        let ids = Set(stretch.sources.compactMap(\.id))
        return try database.transcripts
            .segments(from: stretch.startedAt, to: stretch.endedAt)
            .filter { record in
                guard record.stream == stream, !record.text.isEmpty else { return false }
                if let id = record.audioSegmentID { return ids.contains(id) }
                return stretch.sources.isEmpty
            }
    }

    func apply(
        _ records: [TranscriptRecord],
        turns: [SpeakerTurn],
        to stretch: SpeechStretch,
        labels: inout SpeakerLabels
    ) throws -> (updated: Int, changes: [TranscriptRecord]) {
        var proposed = labels
        let changed = SpeakerRelabel.changedRecords(
            records.filter(stretch.transcripts.contains),
            turns: turns,
            stretchStart: stretch.startedAt,
            labels: &proposed
        )
        let updated = try database.transcripts.updateSpeakers(of: changed) {
            let saver = TranscriptSaver(database: database)
            for source in stretch.sources { try saver.requireSource(source) }
            guard try self.records(for: stretch) == records else {
                throw TranscriptSaver.SourceChanged()
            }
        }
        labels = proposed
        return (updated, changed)
    }
}
