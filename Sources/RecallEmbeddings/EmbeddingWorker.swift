import Foundation

public struct EmbeddingWorker: Sendable {
    private let engine: any EmbeddingEngine

    public init(engine: any EmbeddingEngine) {
        self.engine = engine
    }

    public func serve<Lines: AsyncSequence>(
        _ lines: Lines,
        write: (String) -> Void
    ) async throws where Lines.Element == String {
        for try await line in lines {
            write(await reply(to: line))
        }
    }

    public func reply(to line: String) async -> String {
        let reply: EmbeddingWorkerReply
        do {
            reply = try await answer(
                EmbeddingWorkerLine.decode(EmbeddingWorkerRequest.self, from: line)
            )
        } catch {
            reply = .failed(String(describing: error))
        }
        return (try? EmbeddingWorkerLine.encode(reply))
            ?? #"{"error":"the worker could not encode its reply"}"#
    }

    private func answer(_ request: EmbeddingWorkerRequest) async throws -> EmbeddingWorkerReply {
        guard let text = request.text else {
            try await engine.prepare()
            return .isReady
        }
        let vectors = try await engine.embed([text], as: request.purpose ?? .document)
        return .vector(vectors.first ?? [])
    }
}
