import FluidAudio
import Foundation

public actor FluidOfflineDiarizer: Diarizer {
    public static let modelName = "speaker diarization (offline)"

    static let windowsPerBatch = 8

    static var config: OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        config.segmentation.batchSize = windowsPerBatch
        return config
    }

    private let progress: ModelProgressHandler?
    private var manager: SharedManager?
    private var lastFailure: (date: Date, error: TranscriptionError)?

    public init(progress: ModelProgressHandler? = nil) {
        self.progress = progress
    }

    public func prepare() async throws {
        _ = try await loadedManager()
    }

    public func speakerTurns(samples: [Float]) async throws -> [SpeakerTurn] {
        let manager = try await loadedManager()
        self.manager = nil
        let result = try await manager.value.process(audio: samples)
        return result.segments
            .filter { !$0.speakerId.isEmpty }
            .map {
                SpeakerTurn(
                    start: TimeInterval($0.startTimeSeconds),
                    end: TimeInterval($0.endTimeSeconds),
                    speakerID: $0.speakerId
                )
            }
            .sorted { $0.start < $1.start }
    }

    private struct SharedManager: @unchecked Sendable {
        let value: OfflineDiarizerManager
    }

    private func loadedManager() async throws -> SharedManager {
        if let manager {
            return manager
        }
        if let lastFailure,
            Date().timeIntervalSince(lastFailure.date) < ParakeetEngine.retryDelay
        {
            throw lastFailure.error
        }
        do {
            progress?(Self.modelName, 0)
            let loaded = SharedManager(value: OfflineDiarizerManager(config: Self.config))
            try await loaded.value.prepareModels()
            progress?(Self.modelName, 1)
            if let manager {
                return manager
            }
            manager = loaded
            return loaded
        } catch {
            let failure = TranscriptionError.modelUnavailable(
                model: Self.modelName,
                reason: error.localizedDescription
            )
            lastFailure = (Date(), failure)
            throw failure
        }
    }
}
