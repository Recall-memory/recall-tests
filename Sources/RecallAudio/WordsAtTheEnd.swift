import Foundation

enum WordsAtTheEnd {
    struct Token: Equatable, Sendable {
        var sureness: Float
        var isPunctuation = false
    }

    struct Heard: Equatable, Sendable {
        var word: TimedWord
        var tokens: [Token]
    }

    typealias Read = (_ samples: [Float]) async throws -> [Heard]

    static let readAtOnce: TimeInterval = 15
    static let secondRead: TimeInterval = 14.8
    static let restOfAWord: TimeInterval = 0.3
    static let leastSound: TimeInterval = 0.15
    static let sameMoment: TimeInterval = 0.5
    static let leastTokens = 2
    static let leastSureness: Float = 0.7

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
            Heard(
                word: TimedWord(
                    text: $0.word.text,
                    start: $0.word.start + offset,
                    end: $0.word.end + offset
                ),
                tokens: $0.tokens
            )
        }
        let added = following(last, in: moved, from: offset).filter {
            $0.word.start >= last.end
                && loud.seconds(from: $0.word.start, to: $0.word.end + restOfAWord) > 0
        }
        return isSure(added) ? words + added.map(\.word) : words
    }

    private static func following(
        _ last: TimedWord,
        in again: [Heard],
        from offset: TimeInterval
    ) -> ArraySlice<Heard> {
        guard last.end > offset else { return again[...] }
        let known = plain(last.text)
        let latest = again.lastIndex {
            abs($0.word.start - last.start) <= sameMoment && plain($0.word.text) == known
        }
        guard let latest else { return [] }
        return again[(latest + 1)...]
    }

    private static func isSure(_ added: [Heard]) -> Bool {
        let tokens = added.flatMap(\.tokens)
        return [tokens, tokens.filter { !$0.isPunctuation }].allSatisfy {
            $0.count >= leastTokens
                && $0.map(\.sureness).reduce(0, +) / Float($0.count) >= leastSureness
        }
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
