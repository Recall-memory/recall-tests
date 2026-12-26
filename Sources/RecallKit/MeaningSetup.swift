import Foundation
import RecallCore
import RecallEmbeddings

public struct MeaningSetup: Sendable {
    public var tier: HardwareTier
    public var folder: ModelFolder
    public var worker: URL?

    public init(
        tier: HardwareTier,
        folder: ModelFolder = .standard(),
        worker: URL? = EmbeddingWorkerLaunch.recallBeside()
    ) {
        self.tier = tier
        self.folder = folder
        self.worker = worker
    }

    public static func load(dataDirectory: URL) throws -> MeaningSetup {
        let config = try ConfigFile.load(dataDirectory: dataDirectory)
        return MeaningSetup(tier: config.transcriptionTier.resolved(for: HardwareTier.current()))
    }

    public var model: EmbeddingModel { EmbeddingModel.forTier(tier) }

    public func engine() -> (any EmbeddingEngine)? {
        guard EmbeddingEngines.isSupported, let worker else {
            return nil
        }
        return WorkerEmbeddingEngine(
            model: model,
            launch: .recallIndexWorker(executable: worker, tier: tier)
        )
    }

    public func installedEngine() -> (any EmbeddingEngine)? {
        folder.isDownloaded(model) ? engine() : nil
    }

    public func inProcessEngine() -> (any EmbeddingEngine)? {
        EmbeddingEngines.engine(for: tier, folder: folder)
    }

    public var unavailableReason: String {
        guard worker != nil || !EmbeddingEngines.isSupported else {
            return "The recall command that runs the model is missing next to this program."
        }
        return EmbeddingEngines.unavailableReason(for: tier, folder: folder)
    }
}
