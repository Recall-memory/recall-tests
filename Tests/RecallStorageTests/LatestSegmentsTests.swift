import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private let now = Date(timeIntervalSince1970: 1_800_000_000)

struct LatestSegmentsTests {
    @Test func aShortTimeDoesNotWalkThroughOlderSpeech() throws {
        let temp = try TempDatabase()
        let database = try temp.openDatabase()
        try database.database.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000)
            INSERT INTO transcript_segments (stream, started_at, ended_at, text)
            SELECT 'mic', 1800000000 - i * 120, 1800000000 - i * 120 + 5, 'remark ' || i FROM n
            """
        )
        func steps(_ body: () throws -> Void) throws -> Int {
            var count = 0
            try database.database.whileWanted({ count += 1 }, body)
            return count
        }
        let walk = try steps {
            let all = try database.transcripts.segments(from: .distantPast, to: .distantFuture)
            #expect(all.count == 20_000)
        }
        #expect(walk > 100)
        let before = try steps {
            let found = try database.transcripts.latestSegments(
                from: now - 600,
                to: now,
                micOnly: true,
                limit: 30
            )
            #expect(found.map(\.text) == (1...5).map { "remark \($0)" })
        }
        let after = try steps {
            let found = try database.transcripts.segments(
                startedFrom: now - 600,
                to: now,
                speaker: nil,
                limit: 30,
                withTextOnly: true,
                micOnly: true
            )
            #expect(found.map(\.text) == (1...5).reversed().map { "remark \($0)" })
        }
        #expect(before <= 40 && after <= 5, "\(before) \(after)")
    }

    @Test(arguments: 1...8)
    func speechReadInPartsIsTheSameAsInOnePiece(seed: UInt64) throws {
        let temp = try TempDatabase()
        let database = try temp.openDatabase()
        var random = SeededGenerator(seed: seed)
        let lengths: [Double] = [4, 60, 7_200, 100_000]
        var lines: [TranscriptRecord] = []
        for index in 0..<300 {
            let start = now - Double(Int.random(in: 0..<4_000, using: &random)) * 90
            let length = lengths.randomElement(using: &random) ?? 4
            lines.append(
                try database.transcripts.insert(
                    TranscriptRecord(
                        stream: Int.random(in: 0..<6, using: &random) == 0 ? .mic : .system,
                        startedAt: start,
                        endedAt: start + length,
                        text: index % 9 == 0 ? "" : "line \(index)"
                    )
                )
            )
        }
        let spans: [(since: Double, until: Double)] = [
            (-400_000, 0), (-200_000, -50_000), (-600, 0),
        ]
        for span in spans {
            let (start, end) = (now + span.since, now + span.until)
            for micOnly in [true, false] {
                let wanted = lines.filter {
                    !$0.text.isEmpty && (!micOnly || $0.stream == .mic) && $0.startedAt < end
                }
                let latest = wanted.filter {
                    $0.endedAt > start && $0.startedAt >= start - 86_400
                }
                let first = wanted.filter { $0.startedAt >= start }
                for rows in [1, 7, 60, 5_000] {
                    for limit in [1, 12, 1_000] {
                        let newest = try database.transcripts.latestSegments(
                            from: start,
                            to: end,
                            micOnly: micOnly,
                            limit: limit,
                            rowsAtATime: rows,
                            betweenReads: {}
                        )
                        #expect(
                            newest.map(\.startedAt)
                                == latest.map(\.startedAt).sorted(by: >).prefix(limit).map { $0 }
                        )
                        #expect(Set(newest.map(\.id)).count == newest.count)
                        #expect(Set(newest.map(\.id)).isSubset(of: Set(latest.map(\.id))))
                        let oldest = try database.transcripts.firstSegments(
                            from: start,
                            to: end,
                            micOnly: micOnly,
                            limit: limit,
                            rowsAtATime: rows,
                            betweenReads: {}
                        )
                        #expect(
                            oldest.map(\.startedAt)
                                == first.map(\.startedAt).sorted().prefix(limit).map { $0 }
                        )
                        #expect(Set(oldest.map(\.id)).count == oldest.count)
                        #expect(Set(oldest.map(\.id)).isSubset(of: Set(first.map(\.id))))
                    }
                }
            }
        }
    }

    @Test func speechIsSavedBetweenTwoParts() throws {
        let temp = try TempDatabase()
        let database = try temp.openDatabase()
        try database.database.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
            INSERT INTO transcript_segments (stream, started_at, ended_at, text)
            SELECT 'system', 1800000000 - i * 60, 1800000000 - i * 60 + 5, 'line ' || i FROM n
            """
        )
        var saved = 0
        func save() {
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = try? database.transcripts.insert(
                    TranscriptRecord(
                        stream: .system,
                        startedAt: now + 60,
                        endedAt: now + 64,
                        text: "saved"
                    )
                )
                done.signal()
            }
            if done.wait(timeout: .now() + 60) == .success { saved += 1 }
        }
        let newest = try database.transcripts.latestSegments(
            from: now - 60_000,
            to: now,
            micOnly: true,
            limit: 30,
            rowsAtATime: 100,
            betweenReads: save
        )
        #expect(newest.isEmpty && saved == 10)
        let oldest = try database.transcripts.firstSegments(
            from: now - 60_000,
            to: now,
            micOnly: true,
            limit: 30,
            rowsAtATime: 100,
            betweenReads: save
        )
        #expect(oldest.isEmpty && saved == 19)
    }

    @Test func speechThatBeganBeforeTheTimeIsFound() throws {
        let temp = try TempDatabase()
        let database = try temp.openDatabase()
        let lines = [
            (-18_000.0, -300.0, "long"), (-900, -870, "over"), (-620, -590, "across"),
            (-60, -50, "in"),
        ]
        for (start, end, text) in lines {
            try database.transcripts.insert(
                TranscriptRecord(
                    stream: .mic,
                    startedAt: now + start,
                    endedAt: now + end,
                    text: text
                )
            )
        }
        let found = try database.transcripts.latestSegments(
            from: now - 600,
            to: now,
            micOnly: true,
            limit: 30
        )
        #expect(found.map(\.text) == ["in", "across", "long"])
    }
}
