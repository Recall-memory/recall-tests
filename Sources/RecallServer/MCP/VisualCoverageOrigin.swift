import Foundation
import RecallStorage

package struct VisualCoverageOrigin: VisualOrigin {
    package init() {}

    package func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface {
        guard let files,
            case .allowed(let proof) = try CoverageReader(database: database, files: files)
                .shareVerdict(for: frame),
            proof.frameID == frame.id, proof.displayID == frame.displayID,
            abs(proof.capturedAt.timeIntervalSince(frame.capturedAt))
                < RecallQueries.visualTimeGrain
        else { return .unproven }
        return .witnessed(
            bundleIDs: proof.apps.bundleIDs,
            browserWindows: proof.apps.browserWindows,
            rules: proof.rules
        )
    }
}
