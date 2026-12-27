import Foundation
import RecallDrive
import RecallStorage

public struct ArchiveReport: Equatable, Sendable {
    public var uploaded: [String] = []
    public var alreadyThere: [String] = []
    public var badCopies: [String] = []
    public var unchecked: [String] = []
    public var errors: [String] = []
    public var offloaded: [String] = []
    public var forgotten: [String] = []

    public var summary: String {
        var line =
            "Archived \(uploaded.count) files to Google Drive; "
            + "\(alreadyThere.count) were there already; "
            + "\(offloaded.count) removed from this Mac; "
            + "\(forgotten.count) deleted copies removed from Drive."
        if !unchecked.isEmpty { line += " \(unchecked.count) copies wait to be checked." }
        if !errors.isEmpty { line += " Not archived: \(errors.joined(separator: "; "))." }
        return line
    }
}

public struct MediaArchiver: Sendable {
    let drive: DriveClient
    let mediaFolder: MediaFolder

    public init(drive: DriveClient, mediaFolder: MediaFolder) {
        self.drive = drive
        self.mediaFolder = mediaFolder
    }

    public static func files(goingIn report: RetentionReport) -> [String] {
        let budget = report.budget
        let video = report.videoSegments + (budget?.videoSegments ?? [])
        let audio = report.audioSegments + (budget?.audioSegments ?? [])
        return video.map(\.file) + audio.map(\.file)
    }

    public func offload(_ job: RetentionJob, now: Date = Date()) async throws
        -> (archive: ArchiveReport, retention: RetentionReport)
    {
        let planned = Self.files(goingIn: try job.run(now: now, dryRun: true))
        let files = planned.filter(isOnThisMac)
        var report = await files.isEmpty ? ArchiveReport() : self.archive(files)
        let ready = report.uploaded + report.alreadyThere
        guard !ready.isEmpty else { return (report, try job.run(now: now, keepsMedia: true)) }
        do {
            let listed = try await drive.list()
            for file in ready {
                if let problem = copyProblem(file, in: listed, checksContent: true) {
                    report.errors.append(problem)
                    continue
                }
                do {
                    try FileManager.default.removeItem(at: try mediaFolder.url(for: file))
                    report.offloaded.append(file)
                } catch {
                    report.errors.append("\(file): \(error)")
                }
            }
        } catch {
            report.errors.append("\(error)")
        }
        return (report, try job.run(now: now, keepsMedia: true))
    }

    public func backUp(
        _ database: RecallDatabase,
        finishedBefore cutoff: Date,
        limit: Int = 100
    ) async throws -> ArchiveReport {
        let video = try database.video.segments(from: .distantPast, to: cutoff)
            .filter { $0.endedAt < cutoff }
            .map(\.file)
        let audio = try database.audioSegments.segments(from: .distantPast, to: cutoff)
            .filter { $0.endedAt < cutoff }
            .map(\.file)
        try DriveForgetList.settle(in: mediaFolder.dataDirectory, with: database)
        let forget = try DriveForgetList.loadPending(in: mediaFolder.dataDirectory)
        let finished = (video + audio).filter { !forget.contains($0) && isOnThisMac($0) }
        guard !finished.isEmpty || !forget.isEmpty else { return ArchiveReport() }
        let stored = try await drive.list()
        var report = try await removeCopies(of: forget, in: stored)
        let copies = Dictionary(grouping: stored, by: \.name)
        checkCopies(of: finished, in: copies, limit: limit, report: &report)
        let files = Array(finished.filter { copies[$0] == nil }.suffix(limit))
        let uploads = await store(files, against: [:], checksCopies: false)
        report.uploaded = uploads.uploaded
        report.errors += uploads.errors
        return report
    }

    func checkCopies(
        of files: [String],
        in stored: [String: [DriveFile]],
        limit: Int,
        report: inout ArchiveReport
    ) {
        var reads = 0
        for file in files.reversed() {
            guard let copies = stored[file] else { continue }
            do {
                let copy = try DriveFile.onlyCopy(of: file, in: copies)
                var isSame = try matches(copy, file, checksContent: false)
                if isSame {
                    let url = try mediaFolder.url(for: file)
                    var md5 = try SavedChecksum.read(for: url)
                    if md5 == nil {
                        guard reads < limit else {
                            report.unchecked.append(file)
                            continue
                        }
                        reads += 1
                        md5 = try SavedChecksum.compute(for: url)
                    }
                    isSame = md5 == copy.md5Checksum
                }
                if isSame {
                    report.alreadyThere.append(file)
                } else {
                    report.badCopies.append(file)
                    report.errors.append("\(file): the copy on Google Drive does not match")
                }
            } catch let error as RestoreError {
                report.badCopies.append(file)
                report.errors.append("\(file): \(error)")
            } catch {
                report.unchecked.append(file)
                report.errors.append("\(file): \(error)")
            }
        }
    }

    public func forgetPending(knownTo database: RecallDatabase? = nil) async throws
        -> ArchiveReport
    {
        if let database {
            try DriveForgetList.settle(in: mediaFolder.dataDirectory, with: database)
        }
        let pending = try DriveForgetList.loadPending(in: mediaFolder.dataDirectory)
        guard !pending.isEmpty else { return ArchiveReport() }
        let stored = try await drive.list()
        if let database, try !holdsAny(of: database, in: stored) { return ArchiveReport() }
        return try await removeCopies(of: pending, in: stored)
    }

    static func isArchived(_ driveFile: String) -> Bool {
        driveFile.hasPrefix(MediaFolder.folderName + "/")
    }

    package func deleteEveryCopy(ifAnyBelongsTo database: RecallDatabase) async throws -> Int {
        try? DriveForgetList.settle(in: mediaFolder.dataDirectory, with: database)
        let copies = try await drive.list().filter { Self.isArchived($0.name) }
        let own = try ownNames(database)
        guard copies.contains(where: { own.contains($0.name) }) else { return 0 }
        let ownLast =
            copies.filter { !own.contains($0.name) } + copies.filter { own.contains($0.name) }
        for copy in ownLast {
            try await drive.delete(id: copy.id)
        }
        return copies.count
    }

    private func holdsAny(of database: RecallDatabase, in copies: [DriveFile]) throws -> Bool {
        let own = try ownNames(database)
        return copies.contains { own.contains($0.name) }
    }

    private func ownNames(_ database: RecallDatabase) throws -> Set<String> {
        try database.mediaFilePaths()
            .union(DriveForgetList.pending(in: mediaFolder.dataDirectory))
    }

    func removeCopies(of pending: Set<String>, in stored: [DriveFile]) async throws
        -> ArchiveReport
    {
        var report = ArchiveReport()
        var failed: Set<String> = []
        for copy in stored where pending.contains(copy.name) {
            do {
                try await drive.delete(id: copy.id)
                report.forgotten.append(copy.name)
            } catch {
                failed.insert(copy.name)
                report.errors.append("\(copy.name): \(error)")
            }
        }
        try DriveForgetList.remove(pending.subtracting(failed), in: mediaFolder.dataDirectory)
        return report
    }

    func isOnThisMac(_ file: String) -> Bool {
        guard let url = try? mediaFolder.url(for: file) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func matches(_ copy: DriveFile, _ file: String, checksContent: Bool) throws -> Bool {
        let url = try mediaFolder.url(for: file)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map { Int64($0) }
        guard checksContent else { return copy.size == size }
        let md5 = try DriveClient.md5(of: url)
        return copy.size == size && copy.md5Checksum == md5
    }

    func copyProblem(_ file: String, in listed: [DriveFile], checksContent: Bool) -> String? {
        do {
            let copy = try DriveFile.onlyCopy(of: file, in: listed)
            if try matches(copy, file, checksContent: checksContent) { return nil }
            return "\(file): the copy on Google Drive does not match"
        } catch {
            return "\(file): \(error)"
        }
    }

    public func archive(_ files: [String]) async -> ArchiveReport {
        let stored: [String: [DriveFile]]
        do {
            stored = Dictionary(grouping: try await drive.list(), by: \.name)
        } catch {
            return ArchiveReport(errors: ["\(error)"])
        }
        return await store(files, against: stored, checksCopies: true)
    }

    func store(
        _ files: [String],
        against stored: [String: [DriveFile]],
        checksCopies: Bool
    ) async -> ArchiveReport {
        var report = ArchiveReport()
        for file in files {
            if let copies = stored[file] {
                if let problem = copyProblem(file, in: copies, checksContent: checksCopies) {
                    report.errors.append(problem)
                } else {
                    report.alreadyThere.append(file)
                }
                continue
            }
            guard file.hasSuffix(".enc") else {
                report.errors.append("\(file): not an encrypted media file")
                continue
            }
            do {
                let url = try mediaFolder.url(for: file)
                let stamp = try SavedChecksum.stamp(of: url)
                let copy = try await drive.upload(url, name: file)
                _ = try DriveFile.onlyCopy(of: file, in: [copy])
                if let md5 = copy.md5Checksum {
                    SavedChecksum.save(md5, for: url, stampedBefore: stamp)
                }
                report.uploaded.append(file)
            } catch let error as DriveError where error == .signedOut || error == .driveFull {
                report.errors.append("\(error)")
                return report
            } catch {
                report.errors.append("\(file): \(error)")
            }
        }
        return report
    }
}
