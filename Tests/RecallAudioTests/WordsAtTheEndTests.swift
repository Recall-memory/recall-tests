import FluidAudio
import Foundation
import Testing

@testable import RecallAudio

@Suite struct WordsAtTheEndTests {
    private let known = [
        TimedWord(text: "over", start: 24, end: 24.4),
        TimedWord(text: "there.", start: 24.5, end: 25),
    ]
    private let missing = [
        TimedWord(text: "near", start: 27.3, end: 27.6),
        TimedWord(text: "the", start: 27.7, end: 27.8),
        TimedWord(text: "castle", start: 27.9, end: 28.5),
    ]

    private actor Reader {
        private(set) var given: [[Float]] = []
        private let answer: [TimedWord]?
        private let length: TimeInterval
        private let sureness: [Float]

        init(
            _ answer: [TimedWord]?,
            length: TimeInterval = 30,
            sureness: [Float] = [0.9, 0.9]
        ) {
            self.answer = answer
            self.length = length
            self.sureness = sureness
        }

        func read(_ samples: [Float]) throws -> [WordsAtTheEnd.Heard] {
            given.append(samples)
            guard let answer else { throw CocoaError(.fileReadUnknown) }
            let offset = length - Double(samples.count) / TestAudio.rate
            return answer.map {
                WordsAtTheEnd.Heard(
                    word: TimedWord(
                        text: $0.text,
                        start: $0.start - offset,
                        end: $0.end - offset
                    ),
                    tokens: sureness.map { WordsAtTheEnd.Token(sureness: $0) }
                )
            }
        }
    }

    private func clip(end: [Float]) -> [Float] {
        TestAudio.silence(seconds: 1) + TestAudio.tone(seconds: 24)
            + TestAudio.silence(seconds: 2) + end
    }

    private var speechAtTheEnd: [Float] {
        clip(end: TestAudio.tone(seconds: 2) + TestAudio.silence(seconds: 1))
    }

    private func result(_ words: [TimedWord], _ samples: [Float], _ reader: Reader) async
        -> [TimedWord]
    {
        await WordsAtTheEnd.adding(to: words, of: samples) { try await reader.read($0) }
    }

    private func isSame(_ first: [TimedWord], _ second: [TimedWord]) -> Bool {
        first.map(\.text) == second.map(\.text)
            && zip(first, second).allSatisfy {
                abs($0.start - $1.start) < 0.001 && abs($0.end - $1.end) < 0.001
            }
    }

    @Test func wordsMissingAtTheEndAreReadAgainAndAdded() async {
        let reader = Reader(known + missing)
        let samples = speechAtTheEnd

        let words = await result(known, samples, reader)

        #expect(isSame(words, known + missing))
        let given = await reader.given
        #expect(given == [Array(samples.suffix(Int(14.8 * TestAudio.rate)))])
    }

    @Test func aQuietEndIsNotReadAgain() async {
        let reader = Reader(known + missing)

        let words = await result(known, clip(end: TestAudio.silence(seconds: 3)), reader)

        #expect(words == known)
        #expect(await reader.given.isEmpty)
    }

    @Test func aClipReadInOneGoIsNotReadAgain() async {
        let reader = Reader(known + missing)
        let words = [TimedWord(text: "there.", start: 4, end: 5)]
        let samples =
            TestAudio.silence(seconds: 1) + TestAudio.tone(seconds: 4)
            + TestAudio.silence(seconds: 2) + TestAudio.tone(seconds: 7)

        #expect(await result(words, samples, reader) == words)
        #expect(await reader.given.isEmpty)
    }

    @Test func aClipOfJustOverOneWindowKeepsEachKnownWordOnce() async {
        let words = (0..<12).map {
            TimedWord(
                text: $0.isMultiple(of: 2) ? "yes" : "no",
                start: Double($0) + 0.1,
                end: Double($0) + 0.5
            )
        }
        let end = [
            TimedWord(text: "yes", start: 13.4, end: 13.8),
            TimedWord(text: "please", start: 14, end: 14.6),
        ]
        let samples =
            TestAudio.silence(seconds: 0.1) + TestAudio.tone(seconds: 11.4)
            + TestAudio.silence(seconds: 1.8) + TestAudio.tone(seconds: 1.5)
            + TestAudio.silence(seconds: 0.4)
        let reader = Reader(Array(words.dropFirst()) + end, length: 15.2)

        let whole = await result(words, samples, reader)

        #expect(isSame(whole, words + end))
        let given = await reader.given
        #expect(given == [Array(samples.suffix(Int(14.8 * TestAudio.rate)))])
    }

    @Test func aClipWithoutAnyWordsIsLeftAlone() async {
        let reader = Reader(missing)

        #expect(await result([], speechAtTheEnd, reader).isEmpty)
        #expect(await reader.given.isEmpty)
    }

    @Test func knownWordsAreNeverDoubled() async {
        let late = [
            TimedWord(text: "over", start: 24.1, end: 24.5),
            TimedWord(text: "There", start: 24.6, end: 25.1),
        ]

        #expect(await result(known, speechAtTheEnd, Reader(late)) == known)
        #expect(
            isSame(await result(known, speechAtTheEnd, Reader(late + missing)), known + missing)
        )
    }

    @Test func aRepeatedLastWordIsNotDoubled() async {
        let early = [
            TimedWord(text: "No", start: 26.81, end: 26.95),
            TimedWord(text: "no,", start: 27.11, end: 27.25),
        ]
        let thanks = TimedWord(text: "thanks.", start: 27.8, end: 28.3)
        let again = [
            TimedWord(text: "No", start: 27, end: 27.2),
            TimedWord(text: "no,", start: 27.3, end: 27.5),
            thanks,
        ]

        let words = await result(early, speechAtTheEnd, Reader(again))

        #expect(isSame(words, early + [thanks]))
    }

    @Test func wordsTheModelIsNotSureOfAreNotAdded() async {
        let unsure = Reader(known + missing, sureness: [0.9, 0.4])
        let sure = Reader(known + missing, sureness: [0.9, 0.6])

        #expect(await result(known, speechAtTheEnd, unsure) == known)
        #expect(isSame(await result(known, speechAtTheEnd, sure), known + missing))
    }

    @Test func aSingleTokenIsNotAdded() async {
        let one = Array(missing.prefix(1))

        #expect(await result(known, speechAtTheEnd, Reader(known + one, sureness: [1])) == known)
        #expect(
            isSame(await result(known, speechAtTheEnd, Reader(known + one)), known + one)
        )
    }

    @Test func aWordBeforeTheEndOfTheLastKnownOneIsNotAdded() async {
        let twice = known + [TimedWord(text: "there.", start: 24.9, end: 25.2)] + missing

        #expect(isSame(await result(known, speechAtTheEnd, Reader(twice)), known + missing))
    }

    @Test func nothingIsAddedWhenTheSecondReadLacksTheLastKnownWord() async {
        let other = [TimedWord(text: "somewhere", start: 24.5, end: 25)] + missing

        #expect(await result(known, speechAtTheEnd, Reader(other)) == known)
    }

    @Test func aLastKnownWordBeforeTheSecondReadNeedsNoMatch() async {
        let early = [TimedWord(text: "Hello.", start: 2, end: 3)]

        #expect(
            isSame(await result(early, speechAtTheEnd, Reader(missing)), early + missing)
        )
    }

    @Test func wordsWithoutSoundAreNotAdded() async {
        let invented = [TimedWord(text: "Okay.", start: 26, end: 26.3)]

        #expect(await result(known, speechAtTheEnd, Reader(known + invented)) == known)
    }

    @Test func aSecondReadThatFailsOrHearsNothingKeepsTheWords() async {
        #expect(await result(known, speechAtTheEnd, Reader(nil)) == known)
        #expect(await result(known, speechAtTheEnd, Reader([])) == known)
    }

    @Test func theEngineReadsTheEndAgain() async throws {
        let first = [token("\u{2581}over", 24, 24.4), token("\u{2581}there", 24.5, 25)]
        let end = [token("\u{2581}ca", 27.9, 28.2), token("stle", 28.2, 28.5)]
        let unsure = end.map { token($0.token, $0.startTime, $0.endTime, 0.3) }
        let samples = speechAtTheEnd

        for (added, text) in [(end, ["over there", "castle"]), (unsure, ["over there"])] {
            let segments = try await engine(first, then: first + added, of: samples)

            #expect(segments.map(\.text) == text)
        }
    }

    @Test func aSureFullStopDoesNotCarryAnUnsureWord() async throws {
        let first = [token("\u{2581}over", 24, 24.4), token("\u{2581}there", 24.5, 25)]
        let samples = speechAtTheEnd

        for (word, stop, text) in [
            (Float(0.69), Float(0.9), ["over there"]),
            (0.9, 0.1, ["over there"]),
            (0.72, 0.9, ["over there", "ice."]),
        ] {
            let end = [
                token("\u{2581}i", 27.9, 28.1, word),
                token("ce", 28.1, 28.3, word),
                token(".", 28.3, 28.4, stop),
            ]
            let segments = try await engine(first, then: first + end, of: samples)

            #expect(segments.map(\.text) == text)
        }
    }

    @Test func punctuationIsNotASecondToken() async throws {
        let first = [token("\u{2581}over", 24, 24.4), token("\u{2581}there", 24.5, 25)]
        let end = [token("\u{2581}yeah", 27.9, 28.3), token(".", 28.3, 28.4)]
        let segments = try await engine(first, then: first + end, of: speechAtTheEnd)

        #expect(segments.map(\.text) == ["over there"])
    }

    private func engine(
        _ whole: [TokenTiming],
        then again: [TokenTiming],
        of samples: [Float]
    ) async throws -> [TranscriptSegment] {
        try await ParakeetEngine.segments(of: samples) { part in
            let offset = Double(samples.count - part.count) / TestAudio.rate
            let tokens = part.count == samples.count ? whole : again
            return ASRResult(
                text: "",
                confidence: 1,
                duration: Double(part.count) / TestAudio.rate,
                processingTime: 0,
                tokenTimings: tokens.map {
                    token($0.token, $0.startTime - offset, $0.endTime - offset, $0.confidence)
                }
            )
        }
    }

    private func token(
        _ text: String,
        _ start: TimeInterval,
        _ end: TimeInterval,
        _ confidence: Float = 0.9
    ) -> TokenTiming {
        TokenTiming(token: text, tokenId: 1, startTime: start, endTime: end, confidence: confidence)
    }
}
