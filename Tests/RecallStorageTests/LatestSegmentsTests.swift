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
        #expect(before <= 20 && after <= 5, "\(before) \(after)")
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
