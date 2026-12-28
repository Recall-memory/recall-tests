import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallServer
@testable import RecallStorage

private let end = Date().timeIntervalSince1970.rounded(.down)
private let topics = [
    "orchard", "kettle", "violin", "harbor", "lantern", "meadow", "copper", "saddle", "thimble",
    "walnut",
]

private struct LongHistory: @unchecked Sendable {
    let folder: URL
    let keys = InMemoryKeyStore()
    let database: RecallDatabase
    let queries: RecallQueries
    let server: MCPServer

    init(pages: Int, length: Int) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        let step = 365.0 * 86_400 / Double(pages)
        let apart = pages / 400
        let words = topics.enumerated().map { "WHEN \($0.offset) THEN '\($0.element)'" }
            .joined(separator: " ")
        try database.database.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(pages))
            INSERT INTO moments
                (id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
            SELECT printf('%08X-0000-4000-8000-%012X', i, i), \(end) - (\(pages) - i + 1) * \(step),
                   'App ' || (i % 20), 'example.app' || (i % 20), 'Window ' || (i % 500), NULL,
                   CASE WHEN i % \(apart) = 0
                       THEN CASE (i / \(apart)) % 10 \(words) END ELSE 'paper' END
                       || ' page ' || i || iif(i % 2 = 0, ' budget', '')
                       || iif(i % 3 > 0, ' schedule', '') || iif(i % 5 > 0, ' invoice', '')
                       || iif(i % 7 > 1, ' customer', '') || ' ' || printf('%.*c', \(length), 'x'),
                   'accessibility', \(end) - (\(pages) - i + 0.5) * \(step)
            FROM n
            """
        )
        queries = RecallQueries(
            database: database,
            searcher: ServiceSearch(database: database, engine: nil),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
        server = MCPServer(queries: queries)
    }

    func ask(_ text: String, of other: MCPServer? = nil) async throws -> Int {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": "ask", "arguments": .object(["q": .string(text)])]),
        ])
        let data = try ServerJSON.encoder.encode(request)
        let reply = try #require(await (other ?? server).handle(data))
        let value = try JSONDecoder().decode(JSONValue.self, from: reply)
        guard case .array(let content)? = value.objectValue?["result"]?.objectValue?["content"],
            let answer = content.first?.objectValue?["text"]?.stringValue,
            case .array(let results)? = try JSONDecoder().decode(
                JSONValue.self,
                from: Data(answer.utf8)
            ).objectValue?["results"]
        else { return 0 }
        return results.count
    }

    func addLastMinutes() throws {
        for index in 1...5 {
            let start = Date().addingTimeInterval(-Double(index) * 50)
            try database.moments.insert(
                Moment(
                    timestamp: start,
                    appName: "Notes",
                    bundleID: "example.notes",
                    windowTitle: "Recent \(index)",
                    text: "recent text \(index)",
                    source: .accessibility,
                    updatedAt: start.addingTimeInterval(40)
                )
            )
            try database.transcripts.insert(
                TranscriptRecord(
                    stream: .mic,
                    startedAt: start,
                    endedAt: start.addingTimeInterval(4),
                    text: "Remark number \(index)."
                )
            )
        }
    }

    func time(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
        ])
        let data = try ServerJSON.encoder.encode(request)
        var times: [Double] = []
        var bytes = 0
        var failed = 0
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            let reply = await server.handle(data) ?? Data()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            bytes = reply.count
            let value = try? JSONDecoder().decode(JSONValue.self, from: reply)
            let result = value?.objectValue?["result"]?.objectValue
            if result == nil || result?["isError"] == .bool(true) { failed += 1 }
        }
        return "\(shown(times)), \(bytes) bytes, \(failed) failed"
    }

    func parts(of text: String) async throws -> (find: Double, reads: Double, screens: Int) {
        let question = AskQuestion(text, now: Date(timeIntervalSince1970: end), zone: .gmt)
        let scope = AskTool.Scope(kind: .all, app: nil, since: nil, until: nil)
        let start = ProcessInfo.processInfo.systemUptime
        let found = try await AskTool.find(text, question, scope: scope, limit: 5, queries: queries)
        let middle = ProcessInfo.processInfo.systemUptime
        var screens = 0
        for item in found.candidates.prefix(AskTool.checkBudget) {
            guard try AskTool.current(item.record, in: database) != nil else { continue }
            if case .screen = item.record { screens += 1 }
        }
        let reads = ProcessInfo.processInfo.systemUptime - middle
        return ((middle - start) * 1_000, reads * 1_000, screens)
    }

    func otherProgram() throws -> RecallDatabase {
        try RecallDatabase.open(in: folder, keyStore: keys)
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

private func saves(
    into database: RecallDatabase,
    from first: Int,
    every pause: Duration
) -> Task<[Double], any Error> {
    Task.detached {
        var times: [Double] = []
        while !Task.isCancelled {
            let moment = Moment(
                timestamp: Date(timeIntervalSince1970: end + Double(first + times.count)),
                appName: "Notes",
                bundleID: "example.notes",
                windowTitle: "Saved meanwhile",
                text: "saved meanwhile \(first + times.count)",
                source: .accessibility
            )
            let start = ProcessInfo.processInfo.systemUptime
            try database.moments.insert(moment)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            try? await Task.sleep(for: pause)
        }
        return times
    }
}

private final class AppSaves: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var times: [Double] = []
    private var failure: (any Error)?

    init(into database: RecallDatabase, from first: Int) {
        let thread = Thread { [self] in
            var count = 0
            var last = UUID()
            while !lock.withLock({ stopped }) {
                let id = UUID()
                let begun = ProcessInfo.processInfo.systemUptime
                do {
                    _ = try database.moments.contains(id: last)
                    try database.moments.insert(
                        Moment(
                            id: id,
                            timestamp: Date(timeIntervalSince1970: end + Double(first + count)),
                            appName: "Notes",
                            bundleID: "example.notes",
                            windowTitle: "Saved meanwhile",
                            text: "saved meanwhile \(first + count)",
                            source: .accessibility
                        )
                    )
                } catch {
                    lock.withLock { failure = error }
                    break
                }
                let waited = ProcessInfo.processInfo.systemUptime - begun
                lock.withLock { times.append(waited * 1_000) }
                last = id
                count += 1
                Thread.sleep(forTimeInterval: max(0, 0.25 - waited))
            }
            done.signal()
        }
        thread.qualityOfService = .default
        thread.start()
    }

    func stop() throws -> [Double] {
        lock.withLock { stopped = true }
        done.wait()
        if let failure { throw failure }
        return times
    }
}

private typealias Asked = (first: Double, last: Double, times: [Double])

private func askAtOnce(
    of history: LongHistory,
    common: Bool,
    since begun: Double
) async throws -> [Asked] {
    try await withThrowingTaskGroup(of: Asked.self) { group in
        for asker in 0..<3 {
            group.addTask(priority: .medium) {
                let server = MCPServer(queries: history.queries)
                let start = ProcessInfo.processInfo.systemUptime
                var last = start
                var times: [Double] = []
                while times.count < 2 || last - begun < 20 {
                    let topic = topics[(asker * 3 + times.count) % topics.count]
                    let before = last
                    let text =
                        common && asker == 0
                        ? "What was on the paper page with the budget, schedule, invoice, customer "
                            + "and \(topic)?"
                        : "What was on the \(topic) page?"
                    let count = try await history.ask(text, of: server)
                    #expect(count == 5, "\(topic)")
                    last = ProcessInfo.processInfo.systemUptime
                    times.append((last - before) * 1_000)
                }
                return (start, last, times)
            }
        }
        var all: [Asked] = []
        for try await asker in group { all.append(asker) }
        return all
    }
}

private func threeAtOnce(
    _ history: LongHistory,
    title: String,
    common: Bool,
    from first: Int
) async throws -> Int {
    let saver = AppSaves(into: history.database, from: first)
    let begun = ProcessInfo.processInfo.systemUptime
    let askers: [Asked]
    do {
        askers = try await askAtOnce(of: history, common: common, since: begun)
    } catch {
        _ = try? await Task.detached { try saver.stop() }.value
        throw error
    }
    let due = Int((ProcessInfo.processInfo.systemUptime - begun) / 0.25)
    let saved = try await Task.detached { try saver.stop() }.value
    let together = (askers.map(\.last).min() ?? 0) - (askers.map(\.first).max() ?? 0)
    let whole = (askers.map(\.last).max() ?? 0) - (askers.map(\.first).min() ?? 0)
    #expect(askers.count == 3 && together > whole / 2)
    let words = common ? "one with common words" : "rare words"
    let name = "\(title), the app saves, three questions at once, \(words)"
    say("\(name): question \(shown(askers.flatMap(\.times)))")
    say("\(name): all three at the same time for \(Int(together)) of \(Int(whole)) s")
    let late = saved.filter { $0 > 250 }.count
    say("\(name): saves, look and insert together, \(shown(saved))")
    say("\(name): \(late) of \(saved.count) saves over 250 ms, \(due) were due")
    return saved.count
}

private func shown(_ times: [Double]) -> String {
    let sorted = times.sorted()
    guard let slowest = sorted.last else { return "none" }
    return "\(sorted.count) times, middle \(Int(sorted[sorted.count / 2])) ms, "
        + "slowest \(Int(slowest)) ms"
}

private func say(_ line: String) {
    FileHandle.standardOutput.write(Data(("ASKWAIT " + line + "\n").utf8))
}

private enum Saver { case nobody, otherProgram, sameConnection }

private struct Scene {
    let name: String
    let saver: Saver
    let known: Bool
    let questions: Int
}

private let scenes = [
    Scene(name: "alone, slow read", saver: .nobody, known: false, questions: 10),
    Scene(name: "another program saves", saver: .otherProgram, known: false, questions: 10),
    Scene(name: "the app saves, slow read", saver: .sameConnection, known: false, questions: 5),
    Scene(name: "the app saves, quick read", saver: .sameConnection, known: true, questions: 10),
    Scene(name: "alone, quick read", saver: .nobody, known: true, questions: 10),
]

@Test(.serialized, arguments: [(50_000, 4_000), (200_000, 4_000), (200_000, 20)])
func aWholeQuestionInALongHistoryIsTimed(pages: Int, length: Int) async throws {
    say("LIMITS a question under 1000 ms in the middle, a save at most 100 ms over no question")
    say("AIM a question at most 200 ms in the middle and 500 ms at worst")
    say("LIMITS with three questions at once and rare words, no save over 250 ms")
    say("CORES \(ProcessInfo.processInfo.activeProcessorCount), everything warm")
    let title = "\(pages) pages of \(length)"
    let onlyThree = ProcessInfo.processInfo.environment["ASK_WAIT"] == "three"
    if onlyThree, pages * length > 500_000_000 {
        say("LEFT OUT \(title), three questions at once could take many minutes")
        return
    }
    let history = try LongHistory(pages: pages, length: length)
    defer { history.remove() }
    let idle = saves(into: history.database, from: 0, every: .milliseconds(100))
    try await Task.sleep(for: .seconds(3))
    idle.cancel()
    var saved = try await idle.value
    say("\(title), no question: saves \(shown(saved))")
    var total = saved.count
    if !onlyThree {
        try history.addLastMinutes()
        let calls: [(name: String, tool: String, arguments: [String: JSONValue])] = [
            ("get_current_context", "get_current_context", [:]),
            ("get_current_context with cwd", "get_current_context", ["cwd": "/tmp/orchard"]),
            ("get_timeline, 10 minutes", "get_timeline", ["since": "10m"]),
            ("get_transcript, 10 minutes", "get_transcript", ["since": "10m"]),
        ]
        for call in calls {
            let spent = try await history.time(call.tool, call.arguments)
            say("\(title), slow read, \(call.name): \(spent)")
        }
    }
    for common in [false, true] {
        total += try await threeAtOnce(history, title: title, common: common, from: total)
    }
    for scene in onlyThree ? [] : scenes {
        if scene.known { _ = try history.database.moments.appNames(limit: 100) }
        let saving: Task<[Double], any Error>? =
            switch scene.saver {
            case .nobody: nil
            case .otherProgram:
                saves(into: try history.otherProgram(), from: total, every: .seconds(2))
            case .sameConnection:
                saves(into: history.database, from: total, every: .milliseconds(250))
            }
        if saving != nil { try await Task.sleep(for: .seconds(1)) }
        var whole: [Double] = []
        for topic in topics.prefix(scene.questions) {
            let start = ProcessInfo.processInfo.systemUptime
            let count = try await history.ask("What was on the \(topic) page?")
            whole.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            #expect(count == 5, "\(topic)")
        }
        say("\(title), \(scene.name): question \(shown(whole))")
        if let saving {
            saving.cancel()
            saved = try await saving.value
            total += saved.count
            say("\(title), \(scene.name): saves \(shown(saved))")
        } else {
            let part = try await history.parts(of: "What was on the orchard page?")
            #expect(part.screens == 20)
            say(
                "\(title), \(scene.name): one question, searching \(Int(part.find)) ms, "
                    + "\(part.screens) reads at the end \(Int(part.reads)) ms"
            )
        }
    }
    say("COMPLETE \(title)")
}
