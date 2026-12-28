import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

private struct Span: Sendable {
    let start: Double
    let end: Double

    var milliseconds: Double { (end - start) * 1_000 }

    func waiting(for held: [Span]) -> Double {
        held.reduce(0) { $0 + max(0, min(end, $1.end) - max(start, $1.start)) * 1_000 }
    }
}

private struct Lookup {
    let whole: Span
    let reads: [Span]
}

private struct Save: Sendable {
    let whole: Span
    let held: Span
}

private final class Saves: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var saves: [Save] = []
    private var failure: (any Error)?

    init(into database: RecallDatabase, after end: Double) {
        let thread = Thread { [self] in
            var count = 0.0
            while !lock.withLock({ stopped }) {
                count += 1
                let line = TranscriptRecord(
                    stream: .system,
                    startedAt: Date(timeIntervalSince1970: end + count),
                    endedAt: Date(timeIntervalSince1970: end + count + 1),
                    text: "saved meanwhile"
                )
                let begun = uptime()
                do {
                    let held = try database.database.locked {
                        let start = uptime()
                        try database.transcripts.insert(line)
                        return Span(start: start, end: uptime())
                    }
                    let save = Save(whole: Span(start: begun, end: uptime()), held: held)
                    lock.withLock { saves.append(save) }
                } catch {
                    lock.withLock { failure = error }
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            done.signal()
        }
        thread.qualityOfService = .default
        thread.start()
    }

    func stop() throws -> [Save] {
        lock.withLock { stopped = true }
        done.wait()
        if let failure { throw failure }
        return saves
    }
}

private func shown(_ times: [Double]) -> String {
    let sorted = times.sorted()
    guard let slowest = sorted.last else { return "none" }
    func tenths(_ time: Double) -> String { String(format: "%.1f", time) }
    return "\(sorted.count) times, middle \(tenths(sorted[sorted.count / 2])) ms, "
        + "slowest \(tenths(slowest)) ms"
}

private func say(_ line: String) {
    FileHandle.standardOutput.write(Data(("SPEECH " + line + "\n").utf8))
}

private enum Verdict: String {
    case inside
    case outlier = "ONE OUTLIER"
    case missed = "MISSED"
}

private func verdict(reads: [Double], whole: [Double], saves: [Double]) -> Verdict {
    let middle = whole.sorted()[whole.count / 2]
    if middle > 250 || (whole.max() ?? 0) > 500 || (saves.max() ?? 0) > 250 { return .missed }
    let over = reads.filter { $0 > 50 }
    if over.isEmpty { return .inside }
    return over.count == 1 && over[0] <= 250 ? .outlier : .missed
}

@Test(.serialized, arguments: [(200, true), (0, true), (200, false), (0, false)])
func theNewestSpeechOfALongHistoryIsTimed(own: Int, newestFirst: Bool) throws {
    say("LIMIT one read with its border, without waiting for a save: at most 50 ms")
    say("LIMIT the whole lookup: middle at most 250 ms, at worst 500")
    say("LIMIT no save over 250 ms anywhere")
    say("LIMIT one read over 50 in the 20 lookups of a line, up to 250 ms, in at most three lines")
    say("CORES \(ProcessInfo.processInfo.activeProcessorCount), everything warm")
    let temp = try TempDatabase()
    let database = try temp.openDatabase()
    let rows = 200_000
    let end = 1_800_000_000.0
    let day = 86_400.0
    let step = 31 * day / Double(rows)
    let isOwn = newestFirst ? "i <= \(own)" : "i > \(rows - own)"
    try database.database.execute(
        """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
        INSERT INTO transcript_segments (stream, started_at, ended_at, speaker, text)
        SELECT iif(\(isOwn), 'mic', 'system'), \(end) - (\(rows) - i + 1) * \(step),
               \(end) - (\(rows) - i + 1) * \(step) + 5, 'Speaker ' || (i % 4),
               'line ' || i || printf('%.*c', 120, 'x')
        FROM n
        """
    )
    let title =
        (newestFirst ? "newest first, " : "oldest first, ")
        + (own > 0 ? "\(own) own lines at the far end" : "no own line")
    var verdicts: [Verdict] = []
    for days in [1.0, 3, 7] {
        for limit in [30, 120] {
            for micOnly in [true, false] {
                for saving in [false, true] {
                    let saves = saving ? Saves(into: database, after: end) : nil
                    var lookups: [Lookup] = []
                    var count = 0
                    for _ in 0..<20 {
                        var reads: [Span] = []
                        let begun = uptime()
                        var part = begun
                        let pause = {
                            reads.append(Span(start: part, end: uptime()))
                            usleep(500)
                            part = uptime()
                        }
                        let from = Date(timeIntervalSince1970: end - days * day)
                        let to = Date(timeIntervalSince1970: end)
                        let store = database.transcripts
                        count =
                            newestFirst
                            ? try store.latestSegments(
                                from: from,
                                to: to,
                                micOnly: micOnly,
                                limit: limit,
                                betweenReads: pause
                            ).count
                            : try store.firstSegments(
                                from: from,
                                to: to,
                                micOnly: micOnly,
                                limit: limit,
                                betweenReads: pause
                            ).count
                        let ended = uptime()
                        reads.append(Span(start: part, end: ended))
                        lookups.append(
                            Lookup(whole: Span(start: begun, end: ended), reads: reads)
                        )
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    let saved = try saves?.stop() ?? []
                    let held = saved.map(\.held)
                    let longest = lookups.map { lookup in
                        lookup.reads.map { $0.milliseconds - $0.waiting(for: held) }.max() ?? 0
                    }
                    let over = lookups.flatMap(\.reads).map {
                        $0.milliseconds - $0.waiting(for: held)
                    }.filter { $0 > 50 }
                    let whole = lookups.map(\.whole.milliseconds)
                    let waits = saved.map(\.whole.milliseconds)
                    let result = verdict(reads: over, whole: whole, saves: waits)
                    verdicts.append(result)
                    say(
                        "\(title), \(Int(days)) days, \(micOnly ? "own lines" : "all lines"), "
                            + "limit \(limit)\(saving ? ", with saves" : ""): \(count) found, "
                            + "longest read \(shown(longest)), whole \(shown(whole)), "
                            + "saves \(shown(waits)), \(result.rawValue)"
                    )
                }
            }
        }
    }
    let outliers = verdicts.filter { $0 == .outlier }.count
    let missed = verdicts.filter { $0 == .missed }.count
    say("SUM \(title): \(verdicts.count) lines, \(outliers) with one outlier, \(missed) missed")
    say("COMPLETE \(title)")
}
