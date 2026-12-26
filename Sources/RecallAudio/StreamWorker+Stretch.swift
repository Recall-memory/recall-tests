import Foundation
import RecallStorage

extension StreamWorker {
    func finishStretch() async {
        let generation = stretchGeneration
        await waitUntilIdle()
        guard generation == stretchGeneration, let open = stretch else { return }
        stretch = nil
        await relabel(open, generation: generation)
    }

    func discardBuffered() {
        stretchGeneration &+= 1
        dropQueue()
        earlyTranscripts.removeAll()
        stretch = nil
        heardWords.keepCuesOnly(of: stream)
    }

    func leaveOutOfStretch(_ source: AudioSegment.Identity) {
        stretch?.removeLast(source)
        if stretch?.sources.isEmpty == true { stretch = nil }
    }

    func extendStretch(with chunk: AudioChunk) -> SpeechStretch? {
        guard relabeler != nil else { return nil }
        var finished: SpeechStretch?
        if let open = stretch, !open.canTake(chunk) {
            finished = open
            stretch = nil
        }
        if stretch == nil { stretch = SpeechStretch(startedAt: chunk.startedAt) }
        stretch?.append(chunk)
        if let source = chunk.audioSegment?.identity, !earlyTranscripts.isEmpty {
            if let rows = earlyTranscripts.removeValue(forKey: source) {
                stretch?.transcripts.include(rows)
            } else {
                earlyTranscripts = earlyTranscripts.filter { $0.key.id > source.id }
            }
        }
        return finished
    }

    func relabel(_ finished: SpeechStretch, generation: Int) async {
        guard let relabeler, generation == stretchGeneration else { return }
        do {
            let records = try relabeler.records(for: finished)
            let turns = try await relabeler.turns(for: finished)
            guard generation == stretchGeneration else { return }
            let result = try relabeler.apply(
                records,
                turns: turns,
                to: finished,
                labels: &labels
            )
            counts.relabeled += result.updated
            if result.updated == result.changes.count {
                fileRows?.include(result.changes)
            }
            counts.relabeledStretches += 1
        } catch is TranscriptSaver.SourceChanged {
            return
        } catch {
            guard generation == stretchGeneration else { return }
            let reason = error.localizedDescription
            logger.error(
                "\(self.stream.rawValue, privacy: .public): relabel: \(reason, privacy: .public)"
            )
        }
    }
}
