import Foundation

enum WordsAtTheEnd {
    typealias Read = (_ samples: [Float]) async throws -> [TimedWord]

    static let readAtOnce: TimeInterval = 15
    static let secondRead: TimeInterval = 14.8
    static let restOfAWord: TimeInterval = 0.3
    static let leastSound: TimeInterval = 0.15
    static let sameMoment: TimeInterval = 0.5

    private static let rate = Double(AudioChunk.transcriptionSampleRate)

    static func adding(
        to words: [TimedWord],
        of samples: [Float],
        read: Read
    ) async -> [TimedWord] {
        let length = Double(samples.count) / rate
        guard length > readAtOnce, let last = words.last else { return words }
        let loud = Sound(in: samples)
        guard loud.seconds(from: last.end + restOfAWord, to: length) >= leastSound else {
            return words
        }
        let end = Array(samples.suffix(Int(secondRead * rate)))
        let offset = Double(samples.count - end.count) / rate
        guard let again = try? await read(end) else { return words }
        let moved = again.map {
            TimedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset)
        }
        return words
            + following(last, in: moved, from: offset).filter {
                $0.start >= last.end && loud.seconds(from: $0.start, to: $0.end + restOfAWord) > 0
            }
    }

    private static func following(
        _ last: TimedWord,
        in again: [TimedWord],
        from offset: TimeInterval
    ) -> ArraySlice<TimedWord> {
        guard last.end > offset else { return again[...] }
        let known = plain(last.text)
        let same = again.indices.filter {
            abs(again[$0].start - last.start) <= sameMoment && plain(again[$0].text) == known
        }
        let closest = same.min {
            abs(again[$0].start - last.start) < abs(again[$1].start - last.start)
        }
        guard let closest else { return [] }
        return again[(closest + 1)...]
    }

    private static func plain(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private struct Sound {
        private let isLoud: [Bool]
        private let frame = ChunkingRules.standard.frameLength

        init(in samples: [Float]) {
            var detector = EnergyVoiceDetector()
            let size = Int(ChunkingRules.standard.frameLength * WordsAtTheEnd.rate)
            isLoud = stride(from: 0, to: samples.count, by: size).map { start in
                let part = samples[start..<min(start + size, samples.count)]
                return detector.isSpeech(part, decibels: part.decibels)
            }
        }

        func seconds(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
            let first = max(0, Int((start / frame).rounded(.up)))
            let last = min(isLoud.count, Int((end / frame).rounded(.up)))
            guard first < last else { return 0 }
            return Double(isLoud[first..<last].filter { $0 }.count) * frame
        }
    }
}
