import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallServer
@testable import RecallStorage

private let end = 1_798_000_000.0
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
                       || ' page ' || i || ' ' || printf('%.*c', \(length), 'x'),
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

    func ask(_ text: String) async throws -> Int {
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
    say("LIMITS too long: a question over 2000 ms, a save that waits over 250 ms")
    let history = try LongHistory(pages: pages, length: length)
    defer { history.remove() }
    let title = "\(pages) pages of \(length)"
    let idle = saves(into: history.database, from: 0, every: .milliseconds(100))
    try await Task.sleep(for: .seconds(3))
    idle.cancel()
    var saved = try await idle.value
    say("\(title), no question: saves \(shown(saved))")
    var total = saved.count
    for scene in scenes {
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
