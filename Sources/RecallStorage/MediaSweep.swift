import Foundation

public struct MediaSweepReport: Equatable, Sendable {
    public var removed = 0
    public var recovered = 0
    public var lost = 0
    public var unread = 0
    public var errors: [String] = []

    public init(
        removed: Int = 0,
        recovered: Int = 0,
        lost: Int = 0,
        unread: Int = 0,
        errors: [String] = []
    ) {
        self.unread = unread
        self.removed = removed
        self.recovered = recovered
        self.lost = lost
        self.errors = errors
    }
}

public struct MediaSweep: Sendable {
    public static let minimumAge: TimeInterval = 15 * 60
    public static let cutShortLookBack: TimeInterval = 7 * 24 * 60 * 60

    let database: RecallDatabase
    let mediaFolder: MediaFolder
    let playbackFolder: URL
    let mediaFiles: LazyMediaFiles?

    public init(
        database: RecallDatabase,
        mediaFolder: MediaFolder,
        playbackFolder: URL? = nil,
        mediaFiles: LazyMediaFiles? = nil
    ) {
        self.database = database
        self.mediaFolder = mediaFolder
        self.mediaFiles = mediaFiles
        self.playbackFolder =
            playbackFolder ?? EncryptedFileStore.playbackFolder(for: mediaFolder.dataDirectory)
    }

    public func run(now: Date = Date(), sparing spared: DateInterval? = nil) throws
        -> MediaSweepReport
    {
        try run(now: now, sparing: spared, beforeRemoving: {})
    }

    func run(
        now: Date,
        sparing spared: DateInterval? = nil,
        beforeRemoving: () throws -> Void
    ) throws -> MediaSweepReport {
        let cutoff = now.addingTimeInterval(-Self.minimumAge)
        var report = MediaSweepReport()
        let discarded = DiscardedVideo(dataDirectory: mediaFolder.dataDirectory)
            .finish(in: database)
        report.removed += discarded.removed
        report.errors += discarded.errors
        recoverPendingRows(now: now, into: &report)
        discardCutShortRows(now: now, into: &report)
        let paths = Self.files(under: mediaFolder.root)
        let all = Set(paths)
        let settled = paths.filter { !isPending($0, among: all) }
        let known = try database.mediaFilePaths()
        let earlier = EarlierHistory(database: database, folder: mediaFolder)
        try beforeRemoving()
        for path in settled {
            let relative = "\(MediaFolder.folderName)/\(path)"
            let isPartial = (path as NSString).lastPathComponent.hasPrefix(".")
            guard isPartial || !known.contains(relative) else { continue }
            let url = mediaFolder.root.appendingPathComponent(path)
            guard !earlier.holds(url, path: path) else { continue }
            remove(url, olderThan: cutoff, sparing: spared, &report) {
                guard !isPartial else { return true }
                let note = PendingMediaRows.sidecarPath(for: relative)
                guard PendingMediaRows.isAbsent(note, in: mediaFolder) else { return false }
                return try !database.isMediaSaved(relative)
            }
        }
        let abandoned = EncryptedFileStore.removeAbandonedPlayback(in: playbackFolder)
        report.removed += abandoned.removed
        report.errors += abandoned.errors
        for path in Self.files(under: playbackFolder) {
            remove(
                playbackFolder.appendingPathComponent(path),
                olderThan: cutoff,
                sparing: spared,
                &report
            ) { true }
        }
        let coverage = CoverageFiles(dataDirectory: mediaFolder.dataDirectory)
            .reap(
                keeping: known,
                olderThan: now.addingTimeInterval(-CoverageFiles.inFlightAllowance),
                sparing: spared,
                isEarlier: earlier.holds,
                isSaved: database.isMediaSaved
            )
        report.removed += coverage.removed
        report.errors += coverage.errors
        return report
    }

    private func recoverPendingRows(now: Date, into report: inout MediaSweepReport) {
        guard let mediaFiles, PendingMediaRows.count(in: mediaFolder) > 0 else { return }
        do {
            let files = try mediaFiles.store()
            let recovery = PendingMediaRows.recover(into: database, files: files, now: now)
            report.recovered = recovery.recovered
            report.lost = recovery.lost
            report.unread = recovery.unread
            report.errors += recovery.errors
        } catch {
            report.unread = PendingMediaRows.count(in: mediaFolder)
            report.errors.append("pending rows: \(error)")
        }
    }

    private func discardCutShortRows(now: Date, into report: inout MediaSweepReport) {
        let from = now.addingTimeInterval(-Self.cutShortLookBack)
        let to = now.addingTimeInterval(Self.cutShortLookBack)
        let mayBeBackedUp = database.database.locked { database.mayHaveBackupLine }
        var lost: [String] = []
        var damaged: [String: Int] = [:]
        do {
            for segment in try database.audioSegments.segments(from: from, to: to)
            where isCutShort(segment.file, expected: segment.bytes) {
                guard !mayBeBackedUp else {
                    damaged[segment.file] = segment.bytes
                    continue
                }
                guard let id = segment.id,
                    try database.audioSegments.delete(id: id, matchingFile: segment.file) != nil
                else { continue }
                lost.append(segment.file)
            }
            for segment in try database.video.segments(from: from, to: to)
            where isCutShort(segment.file, expected: segment.bytes) {
                guard !mayBeBackedUp else {
                    damaged[segment.file] = segment.bytes
                    continue
                }
                guard let id = segment.id,
                    try database.video.deleteSegment(id: id, matchingFile: segment.file) != nil
                else { continue }
                lost.append(segment.file)
            }
        } catch {
            report.errors.append("cut-short check: \(error)")
        }
        var count = lost.count
        for file in lost {
            do {
                try mediaFolder.delete(file)
            } catch {
                report.errors.append("\(file): \(error)")
            }
        }
        for (file, bytes) in damaged where isCutShort(file, expected: bytes) {
            do {
                if try mediaFolder.delete(file) { count += 1 }
            } catch {
                report.errors.append("\(file): \(error)")
            }
        }
        guard count > 0 else { return }
        report.lost += count
        MediaLossLog(dataDirectory: mediaFolder.dataDirectory).record(count, at: now)
    }

    private func isCutShort(_ relativePath: String, expected: Int) -> Bool {
        guard expected > 0, let url = try? mediaFolder.url(for: relativePath),
            let size = try? EncryptedFileStore.size(of: url)
        else { return false }
        return size < expected
    }

    func isPending(_ path: String, among all: Set<String>) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        let prefix = folder.isEmpty ? "" : folder + "/"
        if PendingMediaRows.isSidecar(path) {
            let media = prefix + PendingMediaRows.mediaName(forSidecar: path)
            if all.contains(where: { $0.hasPrefix(media) && !PendingMediaRows.isSidecar($0) }) {
                return true
            }
            let expected = PendingMediaRows.mediaPath(
                forSidecar: "\(MediaFolder.folderName)/\(path)"
            )
            return expected.map { !PendingMediaRows.isAbsent($0, in: mediaFolder) } ?? false
        }
        guard !(path as NSString).lastPathComponent.hasPrefix(".") else { return false }
        let relative = "\(MediaFolder.folderName)/\(path)"
        let sidecar = PendingMediaRows.sidecarPath(for: relative)
        return all.contains(String(sidecar.dropFirst(MediaFolder.folderName.count + 1)))
            || !PendingMediaRows.isAbsent(sidecar, in: mediaFolder)
    }

    private func remove(
        _ url: URL,
        olderThan cutoff: Date,
        sparing spared: DateInterval?,
        _ report: inout MediaSweepReport,
        isLoose: () throws -> Bool
    ) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let changed = attributes?[.modificationDate] as? Date, changed < cutoff,
            spared?.contains(changed) != true
        else { return }
        do {
            if try UnsavedMedia.removeIfLoose(url, isLoose: isLoose) { report.removed += 1 }
        } catch {
            report.errors.append("\(url.lastPathComponent): \(error)")
        }
    }

    static func files(under root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var paths: [String] = []
        while let path = walker.nextObject() as? String {
            if walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                paths.append(path)
            }
        }
        return paths
    }
}

extension RecallDatabase {
    package func isMediaSaved(_ file: String) throws -> Bool {
        try database.locked {
            let statement = try database.prepare(
                "SELECT 1 FROM audio_segments WHERE file = ?1 "
                    + "UNION ALL SELECT 1 FROM video_segments WHERE file = ?1 LIMIT 1"
            )
            try statement.bind(file, at: 1)
            return try statement.step()
        }
    }

    package func hasLostItsMedia(in directory: URL, since began: Date) throws -> Bool {
        guard try mediaFilePaths().isEmpty else { return false }
        let folder = MediaFolder(dataDirectory: directory)
        let earlier = EarlierHistory(database: self, folder: folder)
        if let startedAt = earlier.startedAt, startedAt < began {
            return earlier.hasUnlistedFilesOfItsOwn()
        }
        return folder.hasFiles() || CoverageFiles(dataDirectory: directory).folder.hasFiles()
    }

    package func mediaFilePaths() throws -> Set<String> {
        try database.locked {
            let statement = try database.prepare(
                "SELECT file FROM audio_segments UNION SELECT file FROM video_segments"
            )
            var paths: Set<String> = []
            while try statement.step() {
                if let path = statement.string(at: 0) {
                    paths.insert(path)
                }
            }
            return paths
        }
    }
}
