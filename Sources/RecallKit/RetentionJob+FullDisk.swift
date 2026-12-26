import Foundation
import RecallCore
import RecallStorage

extension RetentionJob {
    enum DeletionStep: Equatable, Sendable {
        case oldText
        case everythingOld
        case recordings(Int)
    }

    static let recordingsPerStep = 100
    static let mostFilesFirst = 10

    private enum Recording {
        case audio(AudioSegment)
        case video(VideoSegment)

        var file: String {
            switch self {
            case .audio(let segment): segment.file
            case .video(let segment): segment.file
            }
        }

        var endedAt: Date {
            switch self {
            case .audio(let segment): segment.endedAt
            case .video(let segment): segment.endedAt
            }
        }
    }

    func cleanFullDisk(now: Date, stopsWhenHeld: Bool, after full: any Error) throws
        -> RetentionReport
    {
        let directory = mediaFolder.dataDirectory
        guard !GoogleDriveSwitch.isOn(in: directory) else { throw full }
        var onlyByAge = self
        onlyByAge.policy.budgetBytes = nil
        onlyByAge.keepsDatabaseCopies = true
        let expired = try onlyByAge.clean(now: now, dryRun: true)
        guard expired.fileErrors.isEmpty else { throw full }
        let room = try makeRoom(from: expired, after: full)
        var report = try onlyByAge.clean(now: now, stopsWhenHeld: stopsWhenHeld)
        report.policy = policy
        report.madeRoom = true
        report.audioSegments = room.audioSegments + report.audioSegments
        report.videoSegments = room.videoSegments + report.videoSegments
        report.frames += room.frames
        report.filesDeleted += room.filesDeleted
        report.fileErrors = room.fileErrors + report.fileErrors
        report.noteDriveCopies(in: directory)
        return report
    }

    private func makeRoom(from expired: RetentionReport, after full: any Error) throws
        -> RetentionReport
    {
        let ownWindows = Set(try database.copyVideo(endedBefore: .distantFuture).map(\.file))
        let recordings =
            (expired.audioSegments.map(Recording.audio)
            + expired.videoSegments.map(Recording.video))
            .sorted {
                let (first, second) = (ownWindows.contains($0.file), ownWindows.contains($1.file))
                return first == second ? $0.endedAt < $1.endedAt : first
            }
        guard !recordings.isEmpty else { throw full }
        var room = RetentionReport(policy: policy, dryRun: false)
        var left = recordings[...]
        var size = 1
        var filesFirst: Set<String> = []
        while !left.isEmpty {
            let step = left.prefix(size)
            do {
                let gone = try deleteRows(of: step, into: &room)
                left = left.dropFirst(step.count)
                size = Self.recordingsPerStep
                for recording in gone {
                    deleteFile(recording.file, wentFirst: filesFirst, into: &room)
                }
                onRemoval()
            } catch  where Self.isDiskFull(error) {
                if size > 1 {
                    size = 1
                } else if filesFirst.count < Self.mostFilesFirst,
                    let file = deleteFirstFile(of: left, ownWindows: ownWindows)
                {
                    filesFirst.insert(file)
                    onRemoval()
                } else {
                    throw error
                }
            }
        }
        return room
    }

    private func deleteRows(of step: ArraySlice<Recording>, into room: inout RetentionReport)
        throws -> [Recording]
    {
        let gone = try database.inTransaction {
            try beforeDeleting(.recordings(step.count))
            let framesBefore = try database.video.frameCount()
            var audio: [AudioSegment] = []
            var video: [VideoSegment] = []
            for recording in step {
                switch recording {
                case .audio(let segment):
                    guard let id = segment.id else { continue }
                    audio += [
                        try database.audioSegments.delete(id: id, matchingFile: segment.file)
                    ].compactMap { $0 }
                case .video(let segment):
                    guard let id = segment.id else { continue }
                    video += [
                        try database.video.deleteSegment(id: id, matchingFile: segment.file)
                    ].compactMap { $0 }
                }
            }
            return (
                audio: audio, video: video, frames: framesBefore - (try database.video.frameCount())
            )
        }
        room.audioSegments += gone.audio
        room.videoSegments += gone.video
        room.frames += gone.frames
        return gone.audio.map(Recording.audio) + gone.video.map(Recording.video)
    }

    private func deleteFile(
        _ file: String,
        wentFirst: Set<String>,
        into room: inout RetentionReport
    ) {
        do {
            let present = try mediaFolder.url(for: file).isFileThere
            try mediaFolder.delete(file)
            if present || wentFirst.contains(file) { room.filesDeleted += 1 }
            try removeFolderIfEmpty(containing: file)
        } catch {
            room.fileErrors.append("\(file): \(error)")
        }
    }

    private func deleteFirstFile(
        of left: ArraySlice<Recording>,
        ownWindows: Set<String>
    ) -> String? {
        for file in left.map(\.file) {
            guard let url = try? mediaFolder.url(for: file), url.isFileThere else { continue }
            if (try? mediaFolder.delete(file)) != nil { return file }
            if ownWindows.contains(file) { return nil }
        }
        return nil
    }

    static func isDiskFull(_ error: any Error) -> Bool {
        if (error as? StorageError)?.isDiskFull == true { return true }
        let failure = error as NSError
        return failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC)
            || failure.domain == NSCocoaErrorDomain
                && failure.code == CocoaError.fileWriteOutOfSpace.rawValue
    }
}

extension URL {
    fileprivate var isFileThere: Bool { FileManager.default.fileExists(atPath: path) }
}
