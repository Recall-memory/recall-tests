import Foundation
import RecallTestSupport
import Testing

@testable import RecallEmbeddings

@Test func theWorkerEngineReturnsOneVectorPerTextInOrder() async throws {
    let worker = try FakeWorkerScript()
    let engine = worker.engine()

    let vectors = try await engine.embed(["first", "second", "third"], as: .document)

    #expect(vectors == [[0.6, 0.8], [0.6, 0.8], [0.6, 0.8]])
    #expect(worker.launches() == 1)
    await engine.stop()
}

@Test func aCrashedWorkerIsReportedAsAnErrorAndTheNextCallStartsAFreshOne() async throws {
    let worker = try FakeWorkerScript()
    let engine = worker.engine()

    await #expect(throws: EmbeddingWorkerError.crashed(signal: SIGKILL)) {
        try await engine.embed(["fine", FakeWorkerScript.crashMarker], as: .document)
    }
    let after = try await engine.embed(["still works"], as: .document)

    #expect(after == [[0.6, 0.8]])
    #expect(worker.launches() == 2)
    await engine.stop()
}

@Test func anErrorReplyFailsTheCallButKeepsTheWorker() async throws {
    let worker = try FakeWorkerScript()
    let engine = worker.engine()

    await #expect(throws: EmbeddingWorkerError.failed("the model refused")) {
        try await engine.embed([FakeWorkerScript.failMarker], as: .document)
    }
    _ = try await engine.embed(["next"], as: .document)

    #expect(worker.launches() == 1)
    await engine.stop()
}

@Test func aWorkerThatNeverAnswersIsKilledAfterTheTimeout() async throws {
    let worker = try FakeWorkerScript()
    let engine = worker.engine(requestTimeout: .milliseconds(300))

    await #expect(throws: EmbeddingWorkerError.timedOut(seconds: 0)) {
        try await engine.embed([FakeWorkerScript.hangMarker], as: .document)
    }
    #expect(try await engine.embed(["next"], as: .document).count == 1)
    await engine.stop()
}

@Test func aWorkerThatClosesItsInputButKeepsRunningTimesOut() async throws {
    let worker = try FakeWorkerScript(
        body: """
            read -r line
            exec 0<&-
            echo '{"ready":true}'
            read -r release < "$0.gate"
            """
    )
    defer { try? FileManager.default.removeItem(at: worker.folder) }
    let gate = worker.executable.path + ".gate"
    try #require(mkfifo(gate, 0o600) == 0)
    let holder = open(gate, O_RDWR | O_CLOEXEC)
    try #require(holder >= 0)
    defer { close(holder) }
    let engine = worker.engine(requestTimeout: .milliseconds(300))

    await #expect(throws: EmbeddingWorkerError.timedOut(seconds: 0)) {
        try await engine.embed(["text"], as: .document)
    }

    await engine.stop()
}

@Test func aWorkerThatClosesOutputCannotHoldTheIndexerUntilItsTimeout() async throws {
    let worker = try FakeWorkerScript()
    defer { try? FileManager.default.removeItem(at: worker.folder) }
    let engine = worker.engine(requestTimeout: .seconds(4))
    let failure = EmbeddingWorkerError.failed("Worker output closed without an exit status")
    await #expect(throws: failure) {
        try await engine.embed([FakeWorkerScript.closeOutputMarker], as: .document)
    }
    #expect(await engine.workerProcessIdentifier == nil)
    #expect(try await engine.embed(["next"], as: .document) == [[0.6, 0.8]])
    #expect(worker.launches() == 2)
    await engine.stop()
}

@Test func aWorkerThatClosesItsInputWhileExitingReportsItsStatus() async throws {
    let worker = try FakeWorkerScript(
        body: """
            read -r line
            exec 0<&-
            echo '{"ready":true}'
            exit 3
            """
    )
    defer { try? FileManager.default.removeItem(at: worker.folder) }
    let engine = worker.engine()

    await #expect(throws: EmbeddingWorkerError.exited(status: 3)) {
        try await engine.embed(["text"], as: .document)
    }
    #expect(await engine.workerProcessIdentifier == nil)
}

@Test func aWorkerThatQuitsBeforeItIsReadyFailsPrepare() async throws {
    let worker = try FakeWorkerScript(body: "exit 3\n")
    let engine = worker.engine()

    await #expect(throws: EmbeddingWorkerError.exited(status: 3)) {
        try await engine.prepare()
    }
}

@Test func aMissingWorkerCannotStart() async throws {
    let engine = WorkerEmbeddingEngine(
        modelID: "missing",
        dimensions: 2,
        maxCharacters: 200,
        launch: EmbeddingWorkerLaunch(executable: temporaryFolder().appendingPathComponent("none"))
    )

    await #expect(throws: EmbeddingWorkerError.self) {
        try await engine.prepare()
    }
}

@Test func concurrentCallsToOneWorkerEachGetTheirOwnVectors() async throws {
    let worker = try FakeWorkerScript()
    let engine = worker.engine()

    let counts = try await withThrowingTaskGroup(of: Int.self) { group in
        for index in 0..<8 {
            group.addTask { try await engine.embed(["text \(index)", "more"], as: .query).count }
        }
        return try await group.reduce(0, +)
    }

    #expect(counts == 16)
    #expect(worker.launches() == 1)
    await engine.stop()
}

@Test func theWorkerGetsOnlyTheModelFolderAndHomeFromTheEnvironment() {
    let launch = EmbeddingWorkerLaunch.recallIndexWorker(
        executable: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        tier: .heavy,
        parentEnvironment: [
            "HOME": "/Users/someone",
            "RECALL_MODELS_DIR": "/tmp/models",
            "RECALL_DATA_DIR": "/tmp/data",
            "RECALL_KEYCHAIN_SERVICE": "throwaway",
            "PATH": "/usr/bin",
        ]
    )

    #expect(launch.arguments == ["index", "worker", "--tier", "heavy"])
    #expect(launch.environment == ["HOME": "/Users/someone", "RECALL_MODELS_DIR": "/tmp/models"])
}

@Test func theWorkerIsTheRecallProgramBesideTheCurrentOne() throws {
    let folder = temporaryFolder()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let app = folder.appendingPathComponent("RecallApp")
    #expect(EmbeddingWorkerLaunch.recallBeside(app) == nil)

    let recall = folder.appendingPathComponent("recall")
    try "#!/bin/sh\n".write(to: recall, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recall.path)

    #expect(EmbeddingWorkerLaunch.recallBeside(app)?.lastPathComponent == "recall")
}

private let patience = Duration.seconds(300)

private struct GatedWorker {
    let script: FakeWorkerScript
    let gate: Int32
    let log: URL

    init() throws {
        script = try FakeWorkerScript(
            body: """
                while IFS= read -r line; do
                  case "$line" in
                    *'"text"'*)
                      echo "$line" >> "$0.texts"
                      read -r release < "$0.gate"
                      echo '{"vector":[0.6,0.8]}' ;;
                    *) echo '{"ready":true}' ;;
                  esac
                done
                """
        )
        let path = script.executable.path + ".gate"
        try #require(mkfifo(path, 0o600) == 0)
        gate = open(path, O_RDWR | O_CLOEXEC)
        try #require(gate >= 0)
        log = URL(fileURLWithPath: script.executable.path + ".texts")
    }

    func engine() -> WorkerEmbeddingEngine {
        script.engine(requestTimeout: patience)
    }

    func release(_ count: Int) {
        for _ in 0..<count { _ = write(gate, "\n", 1) }
    }

    func texts() -> [String] {
        let lines = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return lines.split(separator: "\n").compactMap { line in
            ["first", "second", "third", "question"].first { line.contains($0) }
        }
    }

    func close() {
        Darwin.close(gate)
        try? FileManager.default.removeItem(at: script.folder)
    }
}

private func until(_ ready: () async -> Bool) async throws {
    let end = ContinuousClock.now + patience
    while await !ready() {
        try #require(ContinuousClock.now < end)
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test func aSearchGetsItsTurnBeforeTheRestOfABatch() async throws {
    let worker = try GatedWorker()
    defer { worker.close() }
    let engine = worker.engine()

    async let batch = engine.embed(["first", "second", "third"], as: .document)
    try await until { worker.texts() == ["first"] }
    async let search = engine.embed(["question"], as: .query)
    try await until { await engine.callsWaiting == 1 }
    worker.release(4)

    #expect(try await search.count == 1)
    #expect(try await batch == [[0.6, 0.8], [0.6, 0.8], [0.6, 0.8]])
    #expect(worker.texts() == ["first", "question", "second", "third"])
    #expect(worker.script.launches() == 1)
    await (engine as any EmbeddingEngine).stop()
}

@Test func aCancelledCallThatWasWaitingNeverReachesTheWorker() async throws {
    let worker = try GatedWorker()
    defer { worker.close() }
    let engine = worker.engine()

    async let first = engine.embed(["first"], as: .document)
    try await until { worker.texts() == ["first"] }
    let waiting = Task { try await engine.embed(["second"], as: .document) }
    try await until { await engine.callsWaiting == 1 }
    waiting.cancel()
    worker.release(2)

    #expect(try await first.count == 1)
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(worker.texts() == ["first"])
    await (engine as any EmbeddingEngine).stop()
}

@Test func stoppingWhileABatchWaitsDoesNotStartTheWorkerAgain() async throws {
    let worker = try GatedWorker()
    defer { worker.close() }
    let engine = worker.engine()

    let search = Task { try await engine.embed(["question"], as: .query) }
    try await until { worker.texts() == ["question"] }
    let batch = Task { try await engine.embed(["first", "second"], as: .document) }
    try await until { await engine.callsWaiting == 1 }
    batch.cancel()
    await (engine as any EmbeddingEngine).stop()

    await #expect(throws: (any Error).self) { try await search.value }
    worker.release(3)
    await #expect(throws: CancellationError.self) { try await batch.value }
    #expect(worker.script.launches() == 1)
    #expect(await engine.workerProcessIdentifier == nil)
}

@Test func eachTextKeepsItsOwnVectorWhenCallsTakeTurns() async throws {
    let script = try FakeWorkerScript(
        body: """
            while IFS= read -r line; do
              case "$line" in
                *'"text"'*)
                  number=${line#*number-}
                  number=${number%%-*}
                  echo "{\\"vector\\":[$number,1]}" ;;
                *) echo '{"ready":true}' ;;
              esac
            done
            """
    )
    defer { try? FileManager.default.removeItem(at: script.folder) }
    let engine = script.engine(requestTimeout: patience)

    try await withThrowingTaskGroup(of: Void.self) { group in
        for caller in 0..<4 {
            group.addTask {
                let numbers = (0..<12).map { caller * 100 + $0 }
                let vectors = try await engine.embed(
                    numbers.map { "number-\($0)-" },
                    as: .document
                )
                #expect(vectors == numbers.map { [Float($0), 1] })
            }
        }
        try await group.waitForAll()
    }

    #expect(script.launches() == 1)
    await (engine as any EmbeddingEngine).stop()
}
