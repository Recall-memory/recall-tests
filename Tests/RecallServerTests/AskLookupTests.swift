import Foundation
import RecallCore
import RecallKit
import SQLCipher
import Testing

@testable import RecallServer
@testable import RecallStorage

private let end = Date().timeIntervalSince1970.rounded(.down)
private let limit = 250.0
private let topics = [
    "orchard", "kettle", "violin", "harbor", "lantern", "meadow", "copper", "saddle", "thimble",
    "walnut",
]

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

private struct Span: Sendable {
    let start: Double
    let end: Double
    var words = ""
    var isLookup = false

    var milliseconds: Double { (end - start) * 1_000 }

    func overlaps(_ other: Span) -> Bool { start < other.end && end > other.start }
}

private final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var current: OpaquePointer?
    private var begun = 0.0
    private var words: String?
    private var done: [Span] = []
    private let handle: OpaquePointer

    init(_ database: RecallDatabase) throws {
        handle = try #require(
            Mirror(reflecting: database.database).children.first { $0.label == "handle" }?.value
                as? OpaquePointer
        )
        let status = sqlite3_trace_v2(
            handle,
            UInt32(SQLITE_TRACE_STMT | SQLITE_TRACE_PROFILE),
            { kind, context, statement, _ in
                guard let context, let statement else { return 0 }
                let watch = Unmanaged<Watch>.fromOpaque(context).takeUnretainedValue()
                watch.note(kind, OpaquePointer(statement))
                return 0
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        try #require(status == SQLITE_OK)
    }

    private func note(_ kind: UInt32, _ statement: OpaquePointer) {
        if let current {
            guard current == statement, kind == UInt32(SQLITE_TRACE_PROFILE) else { return }
            let span = Span(
                start: begun,
                end: uptime(),
                words: words ?? "",
                isLookup: words != nil
            )
            self.current = nil
            guard span.isLookup || span.milliseconds >= 20 else { return }
            lock.withLock { done.append(span) }
        } else if kind == UInt32(SQLITE_TRACE_STMT) {
            current = statement
            begun = uptime()
            words = Self.words(of: statement)
        }
    }

    private static func words(of statement: OpaquePointer) -> String? {
        guard let text = sqlite3_sql(statement), strstr(text, "_fts MATCH") != nil,
            let expanded = sqlite3_expanded_sql(statement)
        else { return nil }
        defer { sqlite3_free(expanded) }
        let parts = String(cString: expanded).components(separatedBy: "_fts MATCH '")
        return parts.count > 1 ? parts[1].components(separatedBy: "'")[0] : ""
    }

    func take() -> [Span] {
        lock.withLock {
            defer { done = [] }
            return done
        }
    }

    func stop() {
        sqlite3_trace_v2(handle, 0, nil, nil)
    }
}

private struct LongHistory: Sendable {
    let folder: URL
    let database: RecallDatabase
    let queries: RecallQueries

    init(pages: Int, length: Int) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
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
    }

    func ask(_ text: String, of server: MCPServer) async throws -> Int {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": "ask", "arguments": .object(["q": .string(text)])]),
        ])
        let data = try ServerJSON.encoder.encode(request)
        let reply = try #require(await server.handle(data))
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

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

private final class AppSaves: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var spans: [Span] = []
    private var failure: (any Error)?

    init(into database: RecallDatabase, from first: Int) {
        let thread = Thread { [self] in
            var count = 0
            var last = UUID()
            while !lock.withLock({ stopped }) {
                let id = UUID()
                let begun = uptime()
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
                let finished = uptime()
                lock.withLock { spans.append(Span(start: begun, end: finished)) }
                last = id
                count += 1
                Thread.sleep(forTimeInterval: max(0, 0.25 - (finished - begun)))
            }
            done.signal()
        }
        thread.qualityOfService = .default
        thread.start()
    }

    var count: Int { lock.withLock { failure == nil ? spans.count : .max } }

    func stop() throws -> [Span] {
        lock.withLock { stopped = true }
        done.wait()
        if let failure { throw failure }
        return spans
    }
}

private struct Scene: Sendable {
    let name: String
    let askers: Int
    let common: Bool
}

private let scenes = [
    Scene(name: "one asker, rare words", askers: 1, common: false),
    Scene(name: "one asker, common words", askers: 1, common: true),
    Scene(name: "three askers, one with common words", askers: 3, common: true),
]

private func question(_ topic: String, common: Bool) -> String {
    common
        ? "What was on the paper page with the budget, schedule, invoice, customer and \(topic)?"
        : "What was on the \(topic) page?"
}

private func ask(
    _ scene: Scene,
    of history: LongHistory,
    until saves: AppSaves
) async throws -> [Span] {
    try await withThrowingTaskGroup(of: [Span].self) { group in
        for asker in 0..<scene.askers {
            group.addTask(priority: .medium) {
                let server = MCPServer(queries: history.queries)
                var spans: [Span] = []
                while spans.count < 3 || saves.count < 60 {
                    let topic = topics[(asker * 3 + spans.count) % topics.count]
                    let begun = uptime()
                    let text = question(topic, common: scene.common && asker == 0)
                    let count = try await history.ask(text, of: server)
                    #expect(count == 5, "\(topic)")
                    spans.append(Span(start: begun, end: uptime()))
                }
                return spans
            }
        }
        var all: [Span] = []
        for try await spans in group { all += spans }
        return all
    }
}

private func alone(_ history: LongHistory) async throws -> [Double] {
    let server = MCPServer(queries: history.queries)
    var times: [Double] = []
    for topic in topics.prefix(5) {
        let begun = uptime()
        let count = try await history.ask(question(topic, common: true), of: server)
        #expect(count == 5, "\(topic)")
        times.append((uptime() - begun) * 1_000)
    }
    return times
}

private func shown(_ times: [Double]) -> String {
    let sorted = times.sorted()
    guard let slowest = sorted.last else { return "none" }
    return "\(sorted.count) times, middle \(Int(sorted[sorted.count / 2])) ms, "
        + "slowest \(Int(slowest)) ms"
}

private func say(_ line: String) {
    FileHandle.standardOutput.write(Data(("LOOKUPS " + line + "\n").utf8))
}

private func report(_ name: String, questions: [Span], saves: [Span], statements: [Span]) {
    let lookups = statements.filter(\.isLookup)
    say("\(name): question \(shown(questions.map(\.milliseconds)))")
    let long = lookups.filter { $0.milliseconds > limit }
    say(
        "\(name): one lookup \(shown(lookups.map(\.milliseconds))), "
            + "\(long.count) of \(lookups.count) over 250 ms"
    )
    let others = statements.filter { !$0.isLookup }.map(\.milliseconds)
    say("\(name): other reads and writes of 20 ms or more: \(shown(others))")
    let byWords = Dictionary(grouping: lookups, by: \.words).map { words, spans in
        (words: words, slowest: spans.map(\.milliseconds).max() ?? 0, count: spans.count)
    }.sorted { $0.slowest > $1.slowest }
    for item in byWords.prefix(6) {
        say("\(name): \(Int(item.slowest)) ms at worst in \(item.count) for: \(item.words)")
    }
    let late = saves.filter { $0.milliseconds > limit }
    say(
        "\(name): saves, look and insert together, \(shown(saves.map(\.milliseconds))), "
            + "\(late.count) of \(saves.count) over 250 ms"
    )
    let asked = saves.filter { save in questions.contains { $0.overlaps(save) } }.count
    say("\(name): \(asked) of \(saves.count) saves came during a question")
    var behindOne = 0
    var behindSeveral = 0
    for save in late.sorted(by: { $0.milliseconds > $1.milliseconds }) {
        let row = lookups.filter { $0.overlaps(save) }
        let longest = row.map(\.milliseconds).max() ?? 0
        if longest > limit { behindOne += 1 } else if row.count > 1 { behindSeveral += 1 }
        let held = row.reduce(0) { $0 + min($1.end, save.end) - max($1.start, save.start) }
        say(
            "\(name): late save of \(Int(save.milliseconds)) ms, \(row.count) lookups meanwhile, "
                + "longest \(Int(longest)) ms, together \(Int(held * 1_000)) ms of the wait"
        )
    }
    say(
        "\(name): late saves with one lookup over 250 ms: \(behindOne), "
            + "with several shorter ones: \(behindSeveral), "
            + "neither: \(late.count - behindOne - behindSeveral)"
    )
}

@Test(.serialized, arguments: [(50_000, 4_000), (200_000, 4_000), (200_000, 20)])
func everyLookupAndSaveIsTimed(pages: Int, length: Int) async throws {
    say("LIMIT no save over 250 ms, counts for 200000 pages of 20, as saved today")
    say("DECIDES one lookup over 250 ms: a pause between lookups isn't enough")
    say("DECIDES all lookups under 250 ms but late saves: a pause between lookups")
    say("DECIDES one asker with common words and no late save: a small item, for later")
    say("CORES \(ProcessInfo.processInfo.activeProcessorCount), everything warm")
    let title = "\(pages) pages of \(length)"
    let history = try LongHistory(pages: pages, length: length)
    defer { history.remove() }
    let plain = try await alone(history)
    let watch = try Watch(history.database)
    defer { watch.stop() }
    let watched = try await alone(history)
    say("\(title), nobody saves, common words, without the timer: question \(shown(plain))")
    say("\(title), nobody saves, common words, with the timer: question \(shown(watched))")
    var total = 0
    for scene in scenes {
        _ = watch.take()
        let saver = AppSaves(into: history.database, from: total)
        let questions: [Span]
        do {
            questions = try await ask(scene, of: history, until: saver)
        } catch {
            _ = try? await Task.detached { try saver.stop() }.value
            throw error
        }
        let saves = try await Task.detached { try saver.stop() }.value
        total += saves.count
        #expect(saves.count >= 60)
        let statements = watch.take()
        let looked = statements.contains(where: \.isLookup)
        #expect(looked)
        report(
            "\(title), \(scene.name)",
            questions: questions,
            saves: saves,
            statements: statements
        )
    }
    say("COMPLETE \(title)")
}
