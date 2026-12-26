import FluidAudio
import Foundation
import RecallCore

public actor ParakeetEngine: TranscriptionEngine {
    public static let retryDelay: TimeInterval = 60
    package static let minimumSamples = ASRConstants.minimumRequiredSamples(
        forSampleRate: AudioChunk.transcriptionSampleRate
    )

    public enum Model: Sendable {
        case english
        case multilingual
    }

    public nonisolated let tier: HardwareTier
    public nonisolated let model: Model
    private let progress: ModelProgressHandler?
    private var manager: AsrManager?
    private var loading: Task<AsrManager, Error>?
    private var lastFailure: (date: Date, error: TranscriptionError)?

    public init(tier: HardwareTier, model: Model = .english, progress: ModelProgressHandler? = nil)
    {
        self.tier = tier
        self.model = model
        self.progress = progress
    }

    public nonisolated var modelName: String {
        model == .english ? "Parakeet v2 (English)" : "Parakeet v3 (multilingual)"
    }

    private nonisolated var version: AsrModelVersion {
        model == .english ? .v2 : .v3
    }

    public func prepare() async throws {
        _ = try await loadedManager()
    }

    public func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        let manager = try await loadedManager()
        guard samples.count >= Self.minimumSamples else { return [] }

        return try await Self.segments(of: samples) { try await Self.read($0, with: manager) }
    }

    static func segments(
        of samples: [Float],
        read: (_ samples: [Float]) async throws -> ASRResult
    ) async throws -> [TranscriptSegment] {
        let result = try await read(samples)
        let words = buildWordTimings(from: result.tokenTimings ?? []).map(timed)
        if words.isEmpty && !result.text.isEmpty {
            return [TranscriptSegment(start: 0, end: result.duration, text: result.text)]
        }
        let whole = await WordsAtTheEnd.adding(to: words, of: samples) {
            heard(in: try await read($0).tokenTimings ?? [])
        }
        return TranscriptSegmentBuilder.segments(from: whole)
    }

    private static func heard(in tokens: [TokenTiming]) -> [WordsAtTheEnd.Heard] {
        var parts: [[TokenTiming]] = []
        for token in tokens where !["", "<blank>", "<pad>"].contains(token.token) {
            if parts.isEmpty || isWordBoundary(token.token) {
                parts.append([token])
            } else {
                parts[parts.count - 1].append(token)
            }
        }
        return parts.flatMap { part in
            buildWordTimings(from: part).map {
                WordsAtTheEnd.Heard(word: timed($0), tokens: part.map(token))
            }
        }
    }

    private static func token(_ token: TokenTiming) -> WordsAtTheEnd.Token {
        WordsAtTheEnd.Token(
            sureness: token.confidence,
            isPunctuation: !token.token.contains { $0.isLetter || $0.isNumber }
        )
    }

    private static func timed(_ word: WordTiming) -> TimedWord {
        TimedWord(text: word.word, start: word.startTime, end: word.endTime)
    }

    private static func read(
        _ samples: [Float],
        with manager: AsrManager
    ) async throws -> ASRResult {
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &state)
    }

    private func loadedManager() async throws -> AsrManager {
        if let manager {
            return manager
        }
        if let lastFailure, Date().timeIntervalSince(lastFailure.date) < Self.retryDelay {
            throw lastFailure.error
        }
        let task =
            loading
            ?? Task { [version, progress, modelName] in
                try await Self.load(version: version, name: modelName, progress: progress)
            }
        loading = task
        do {
            let loaded = try await task.value
            manager = loaded
            loading = nil
            return loaded
        } catch {
            loading = nil
            let failure = Self.failure(for: error, model: modelName)
            lastFailure = (Date(), failure)
            throw failure
        }
    }

    static func failure(for error: any Error, model: String) -> TranscriptionError {
        let reason = error.localizedDescription
        return ModelNetworkFailure.matches(error)
            ? .modelUnreachable(model: model, reason: reason)
            : .modelUnavailable(model: model, reason: reason)
    }

    private static func load(
        version: AsrModelVersion,
        name: String,
        progress: ModelProgressHandler?
    ) async throws -> AsrManager {
        let models = try await AsrModels.downloadAndLoad(
            version: version,
            progressHandler: fluidProgress(progress, model: name)
        )
        let config = ASRConfig(
            tdtConfig: TdtConfig(blankId: version.blankId),
            encoderHiddenSize: version.encoderHiddenSize
        )
        let manager = AsrManager(config: config)
        try await manager.loadModels(models)
        return manager
    }
}
