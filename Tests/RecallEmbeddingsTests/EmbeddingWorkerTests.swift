import Foundation
import RecallTestSupport
import Testing

@testable import RecallEmbeddings

private func reply(to request: EmbeddingWorkerRequest) async throws -> EmbeddingWorkerReply {
    let worker = EmbeddingWorker(engine: HashingEmbeddingEngine(dimensions: 8))
    let line = try EmbeddingWorkerLine.encode(request)
    return try EmbeddingWorkerLine.decode(
        EmbeddingWorkerReply.self,
        from: await worker.reply(to: line)
    )
}

@Test func theWorkerSaysReadyOnceTheModelIsLoaded() async throws {
    #expect(try await reply(to: .prepare) == .isReady)
}

@Test func theWorkerAnswersATextWithItsVector() async throws {
    let expected = try await HashingEmbeddingEngine(dimensions: 8).embed(["budget"], as: .document)

    #expect(try await reply(to: .embed("budget", as: .document)) == .vector(expected[0]))
}

@Test func theWorkerAnswersGarbageWithAnErrorAndKeepsGoing() async throws {
    let worker = EmbeddingWorker(engine: HashingEmbeddingEngine(dimensions: 8))
    var written: [String] = []
    let lines = AsyncStream<String> { continuation in
        continuation.yield("not json")
        continuation.yield(#"{"text":"budget","purpose":"query"}"#)
        continuation.finish()
    }

    try await worker.serve(lines) { written.append($0) }

    #expect(written.count == 2)
    #expect(written[0].contains("error"))
    #expect(written[1].contains("vector"))
}

@Test func requestsAndRepliesAreSingleLines() throws {
    let line = try EmbeddingWorkerLine.encode(EmbeddingWorkerRequest.embed("a\nb", as: .document))

    #expect(!line.contains("\n"))
}

@Test func unicodeLineBreaksStayInsideOneLine() throws {
    let text = "a\u{85}b\u{2028}c\u{2029}d\u{2028}\u{301}e"
    let line = try EmbeddingWorkerLine.encode(EmbeddingWorkerRequest.embed(text, as: .document))

    let decoded = try EmbeddingWorkerLine.decode(EmbeddingWorkerRequest.self, from: line)
    let breaksLine = line.unicodeScalars.contains {
        $0.properties.isPatternWhitespace && $0 != " "
    }
    #expect(!breaksLine)
    #expect(decoded.text == text)
}

@Test func aLineBreakBeforeAnAccentKeepsRequestsAndRepliesInStep() async throws {
    let engine = HashingEmbeddingEngine(dimensions: 8)
    let texts = ["first", "mid\u{2028}\u{301}dle", "third"]
    let input = try texts.map {
        try EmbeddingWorkerLine.encode(EmbeddingWorkerRequest.embed($0, as: .document)) + "\n"
    }
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: Data(input.joined().utf8))
    try pipe.fileHandleForWriting.close()
    var written: [String] = []

    try await EmbeddingWorker(engine: engine).serve(pipe.fileHandleForReading.bytes.lines) {
        written.append($0)
    }

    let replies = try written.map {
        try EmbeddingWorkerLine.decode(EmbeddingWorkerReply.self, from: $0)
    }
    let expected = try await engine.embed(texts, as: .document)
    #expect(replies == expected.map { .vector($0) })
}
