import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import Testing

private let crashMarker = "SYNTHETIC-ROW-THAT-CRASHES-THE-MODEL"

private struct CrashingWorker {
    let executable: URL
    let launchLog: URL

    init() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-crashing-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        executable = folder.appendingPathComponent("worker.sh")
        launchLog = folder.appendingPathComponent("launches.log")
        let script = """
            #!/bin/sh
            echo launch >> '\(launchLog.path)'
            while IFS= read -r line; do
              case "$line" in
                *\(crashMarker)*) kill -KILL $$ ;;
                *'"text"'*) echo '{"vector":[0.6,0.8]}' ;;
                *) echo '{"ready":true}' ;;
              esac
            done
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
    }

    func engine() -> WorkerEmbeddingEngine {
        WorkerEmbeddingEngine(
            modelID: "crashing-worker",
            dimensions: 2,
            maxCharacters: 200,
            launch: EmbeddingWorkerLaunch(executable: executable, requestTimeout: .seconds(60))
        )
    }

    var launches: Int {
        let log = (try? String(contentsOf: launchLog, encoding: .utf8)) ?? ""
        return log.split(separator: "\n").count
    }
}

private let dayLater: @Sendable () -> Date = { MeaningFixture.start.addingTimeInterval(86_400) }

private func fixtureWithACrashingRow() throws -> (MeaningFixture, Moment) {
    let fixture = try MeaningFixture()
    try fixture.addMoment("quarterly budget spreadsheet")
    let crashing = try fixture.addMoment("notes \(crashMarker) more notes", minutes: 1)
    try fixture.addTranscript("we moved the launch to friday", minutes: 2)
    return (fixture, crashing)
}

private func settledMoment(_ text: String) -> Moment {
    Moment(
        timestamp: Date().addingTimeInterval(-3_600),
        appName: "Notes",
        bundleID: "com.example.notes",
        windowTitle: "Untitled",
        text: text,
        source: .accessibility
    )
}

@Test func aRowThatCrashesTheWorkerIsMarkedFailedAndTheRestAreIndexed() async throws {
    let (fixture, _) = try fixtureWithACrashingRow()
    let worker = try CrashingWorker()
    let engine = worker.engine()
    let indexer = EmbeddingIndexer(database: fixture.database, engine: engine, battery: .never)

    let embedded = try await indexer.indexAll(now: dayLater)
    await engine.stop()

    let counts = try fixture.database.embeddings.counts(model: engine.modelID)
    #expect(embedded == 2)
    #expect(counts.indexedMoments == 1)
    #expect(counts.indexedTranscripts == 1)
    #expect(counts.failedMoments == 1)
    #expect(counts.pendingTotal == 0)
    #expect(worker.launches == 1 + EmbeddingIndexer.attemptsPerRow)
}

@Test func aFailedRowIsNotTriedAgainOnTheNextStart() async throws {
    let (fixture, _) = try fixtureWithACrashingRow()
    let worker = try CrashingWorker()
    let first = worker.engine()
    try await EmbeddingIndexer(database: fixture.database, engine: first, battery: .never)
        .indexAll(now: dayLater)
    await first.stop()
    let launchesBefore = worker.launches

    let second = worker.engine()
    let embedded = try await EmbeddingIndexer(
        database: fixture.database,
        engine: second,
        battery: .never
    ).indexAll(now: dayLater)
    await second.stop()

    #expect(embedded == 0)
    #expect(worker.launches == launchesBefore + 1)
}

@Test func retryingFailedRowsQueuesThemAgain() async throws {
    let (fixture, _) = try fixtureWithACrashingRow()
    let worker = try CrashingWorker()
    let engine = worker.engine()
    try await EmbeddingIndexer(database: fixture.database, engine: engine, battery: .never)
        .indexAll(now: dayLater)
    await engine.stop()

    let cleared = try fixture.database.embeddings.clearFailures(model: engine.modelID)
    let counts = try fixture.database.embeddings.counts(model: engine.modelID)

    #expect(cleared == 1)
    #expect(counts.failedTotal == 0)
    #expect(counts.pendingMoments == 1)
}

@Test func theRunningIndexerSurvivesACrashingRowAndReportsTheFailedCount() async throws {
    let fixture = try MeaningFixture()
    try fixture.database.moments.insert(settledMoment("quarterly budget spreadsheet"))
    try fixture.database.moments.insert(settledMoment("notes \(crashMarker) more notes"))
    let worker = try CrashingWorker()
    let engine = worker.engine()
    let rests = IndexerRests()
    let indexer = EmbeddingIndexer(
        database: fixture.database,
        engine: engine,
        battery: .never,
        idleSleep: .milliseconds(50),
        sleep: { await rests.sleep($0) }
    )

    try await indexer.start()
    await rests.until { await indexer.statusLine().contains("1 failed") }
    let line = await indexer.statusLine()
    await indexer.stop()
    await engine.stop()

    #expect(line.contains("1 failed"))
}

@Test func changingTheTextOfAFailedRowQueuesItAgain() async throws {
    let (fixture, crashing) = try fixtureWithACrashingRow()
    let worker = try CrashingWorker()
    let engine = worker.engine()
    try await EmbeddingIndexer(database: fixture.database, engine: engine, battery: .never)
        .indexAll(now: dayLater)
    await engine.stop()

    var fixed = crashing
    fixed.text = "fixed text"
    try fixture.database.moments.update(fixed)
    let counts = try fixture.database.embeddings.counts(model: engine.modelID)

    #expect(counts.failedTotal == 0)
    #expect(counts.pendingMoments == 1)
}

private struct CrashedEngine: EmbeddingEngine {
    let modelID = "crashed"
    let dimensions = 2
    let maxCharacters = 200

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        throw EmbeddingWorkerError.crashed(signal: SIGSEGV)
    }
}

@Test func hybridSearchFallsBackToKeywordsWhenTheModelCrashes() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("dentist appointment on tuesday")

    let response = try await fixture.service(engine: CrashedEngine())
        .search(SearchRequest(query: "dentist"))

    #expect(response.mode == .keyword)
    #expect(response.items.first?.text == "dentist appointment on tuesday")
    #expect(response.note?.hasPrefix("Keyword search only.") == true)
}

@Test func meaningOnlySearchStillReportsACrashedModel() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("dentist appointment on tuesday")

    await #expect(throws: EmbeddingWorkerError.self) {
        try await fixture.service(engine: CrashedEngine())
            .search(SearchRequest(query: "dentist", mode: .meaning))
    }
}

@Test func stoppingTheIndexerStopsTheWorker() async throws {
    let (fixture, _) = try fixtureWithACrashingRow()
    let worker = try CrashingWorker()
    let engine = worker.engine()
    let indexer = EmbeddingIndexer(database: fixture.database, engine: engine, battery: .never)
    try await indexer.indexAll(now: dayLater)
    #expect(await engine.workerProcessIdentifier != nil)

    await indexer.stop()

    #expect(await engine.workerProcessIdentifier == nil)
    await engine.stop()
}

private final class CountingCrashedEngine: EmbeddingEngine, @unchecked Sendable {
    let modelID = "crashed"
    let dimensions = 2
    let maxCharacters = 200
    private let lock = NSLock()
    private var stops = 0

    var stopCount: Int { lock.withLock { stops } }

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        throw EmbeddingWorkerError.crashed(signal: SIGSEGV)
    }

    func stop() async {
        lock.withLock { stops += 1 }
    }
}

@Test func manyRowsFailingInARowIsASystemFaultAndMarksNothing() async throws {
    let fixture = try MeaningFixture()
    for index in 0..<5 {
        try fixture.addMoment("ordinary note number \(index)", minutes: Double(index))
    }
    let engine = CountingCrashedEngine()
    let indexer = EmbeddingIndexer(database: fixture.database, engine: engine, battery: .never)

    await #expect(throws: EmbeddingIndexerFault.self) {
        try await indexer.indexAll(now: dayLater)
    }

    let counts = try fixture.database.embeddings.counts(model: engine.modelID)
    #expect(counts.failedTotal == 0)
    #expect(counts.pendingMoments == 5)
    #expect(engine.stopCount >= 1)
}

@Test func transcriptsOfOnlyNewlinesNeitherWaitNorBlockTheQueue() async throws {
    let fixture = try MeaningFixture()
    for index in 0..<17 {
        try fixture.addTranscript(index.isMultiple(of: 2) ? "\n\n" : " \t\r\n ", minutes: 10)
    }
    try fixture.addTranscript("we moved the launch to friday", minutes: 1)
    let indexer = EmbeddingIndexer(
        database: fixture.database,
        engine: fixture.engine,
        battery: .never
    )

    let embedded = try await indexer.indexAll(now: dayLater)

    let counts = try fixture.database.embeddings.counts(model: fixture.engine.modelID)
    #expect(embedded == 1)
    #expect(counts.pendingTotal == 0)
    #expect(counts.failedTotal == 0)
}
