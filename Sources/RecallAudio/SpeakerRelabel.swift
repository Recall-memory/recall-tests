import Foundation
import RecallStorage

public enum SpeakerRelabel {
    public static func changedRecords(
        _ records: [TranscriptRecord],
        turns: [SpeakerTurn],
        stretchStart: Date,
        labels: inout SpeakerLabels
    ) -> [TranscriptRecord] {
        let records = records.filter { record in
            guard let label = record.speaker else { return true }
            return SpeakerLabels.isNumbered(label)
        }
        guard !records.isEmpty, !turns.isEmpty else { return [] }
        let offlineIDs = speakerIDs(for: records, turns: turns, stretchStart: stretchStart)
        let names = newNames(
            records: records,
            offlineIDs: offlineIDs,
            stretchStart: stretchStart,
            labels: &labels
        )
        var changed: [TranscriptRecord] = []
        for (record, offlineID) in zip(records, offlineIDs) {
            guard let offlineID, let name = names[offlineID], name != record.speaker else {
                continue
            }
            var updated = record
            updated.speaker = name
            changed.append(updated)
        }
        return changed
    }

    private static func speakerIDs(
        for records: [TranscriptRecord],
        turns: [SpeakerTurn],
        stretchStart: Date
    ) -> [String?] {
        var turnOffsets: [TimeInterval: TimeInterval] = [:]
        for turn in turns {
            for offset in [turn.start, turn.end] {
                let timestamp = (stretchStart + offset).timeIntervalSince1970
                turnOffsets[timestamp] = min(turnOffsets[timestamp] ?? offset, offset)
            }
        }
        func offset(of date: Date) -> TimeInterval {
            turnOffsets[date.timeIntervalSince1970] ?? date.timeIntervalSince(stretchStart)
        }
        let alignedTurns = turns.map {
            SpeakerTurn(
                start: offset(of: stretchStart + $0.start),
                end: offset(of: stretchStart + $0.end),
                speakerID: $0.speakerID
            )
        }
        let segments = records.map {
            TranscriptSegment(
                start: offset(of: $0.startedAt),
                end: offset(of: $0.endedAt),
                text: ""
            )
        }
        return SpeakerAssignment.speakerIDs(for: segments, turns: alignedTurns)
    }

    private static func newNames(
        records: [TranscriptRecord],
        offlineIDs: [String?],
        stretchStart: Date,
        labels: inout SpeakerLabels
    ) -> [String: String] {
        var speech: [String: TimeInterval] = [:]
        var shared: [String: [String: TimeInterval]] = [:]
        for (record, offlineID) in zip(records, offlineIDs) {
            guard let offlineID else { continue }
            let seconds = record.endedAt.timeIntervalSince(record.startedAt)
            speech[offlineID, default: 0] += seconds
            if let live = record.speaker {
                shared[offlineID, default: [:]][live, default: 0] += seconds
            }
        }
        let order = speech.keys.sorted {
            speech[$0] == speech[$1] ? $0 < $1 : speech[$0, default: 0] > speech[$1, default: 0]
        }
        var names: [String: String] = [:]
        var taken: Set<String> = []
        for offlineID in order {
            let candidates = (shared[offlineID] ?? [:]).sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }
            var name = candidates.first { !taken.contains($0.key) }?.key ?? ""
            var attempt = 0
            while name.isEmpty || taken.contains(name) {
                let freshID =
                    "stretch \(stretchStart.timeIntervalSince1970) \(offlineID) \(attempt)"
                name = labels.label(for: freshID) ?? ""
                attempt += 1
            }
            names[offlineID] = name
            taken.insert(name)
        }
        return names
    }
}
