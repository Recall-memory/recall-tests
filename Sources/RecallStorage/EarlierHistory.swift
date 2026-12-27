import Darwin
import Foundation
import RecallCore

package struct EarlierRecording: Equatable, Sendable {
    package let url: URL
    package let kind: MediaKind
    package let bytes: Int64
    package let started: Date
    package let ended: Date
    package let isPlayable: Bool
    package let mediaFile: String?
    let owner: String?

    package func overlaps(from start: Date, to end: Date) -> Bool {
        started < end && ended >= start
    }
}

package struct HistoryFiles {
    package var recordings: [EarlierRecording] = []
    package var audioBytes: Int64 = 0
    package var videoBytes: Int64 = 0

    fileprivate mutating func count(_ path: String, _ info: stat) {
        switch path.split(separator: "/").first.flatMap({ MediaKind(rawValue: String($0)) }) {
        case .audio: audioBytes += Int64(info.st_size)
        case .video: videoBytes += Int64(info.st_size)
        case nil: break
        }
    }
}

struct HistoryStart {
    static let widestTimeZoneGap: TimeInterval = 26 * 60 * 60

    let date: Date
    let isRestore: Bool
    private let day: String

    init(date: Date) {
        self.date = date
        isRestore = false
        day = MediaFolder.day(of: date)
    }

    init(restoredAt date: Date) {
        self.date = date
        isRestore = true
        day = MediaFolder.day(of: date.addingTimeInterval(Self.widestTimeZoneGap))
    }

    init?(of file: URL) {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return nil }
        self.init(date: Date(info.st_birthtimespec))
    }

    static func ofItsRecordings(_ database: URL, in directory: URL) -> HistoryStart? {
        guard let begun = HistoryStart(of: database) else { return nil }
        let file = directory.appendingPathComponent(RecallConfig.restoredFileName)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return errno == ENOENT ? begun : nil }
        let restore = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode(Restore.self, from: $0)
        }
        let date = restore?.restoredAt ?? Date(info.st_mtimespec)
        return date > begun.date ? HistoryStart(restoredAt: date) : begun
    }

    private struct Restore: Decodable { var restoredAt: Date? }

    static func begin(_ file: URL, in directory: URL) throws {
        let now = Date()
        let newestFile = MediaFolder(dataDirectory: directory).newestFileDate()
        let copies = DatabaseUpgrade.backups(in: directory).map(\.date)
        let newest = (copies + [newestFile].compactMap { $0 }).max()
        do {
            try mark(file, at: max(now, newest?.addingTimeInterval(2) ?? now))
        } catch {
            guard newestFile == nil || HistoryStart(of: file).map({ $0.date > now - 60 }) ?? false
            else { throw error }
        }
    }

    static func mark(_ file: URL, at date: Date) throws {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        let seconds = date.timeIntervalSince1970.rounded(.down)
        var created = timespec(
            tv_sec: Int(seconds),
            tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1e9)
        )
        let size = MemoryLayout<timespec>.size
        guard setattrlist(file.path, &attributes, &created, size, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func isAfter(created: Date, changed: Date, day fileDay: String?) -> Bool {
        min(created, changed) < date
            || fileDay.map { $0 < day || isRestore && $0 == day } ?? false
    }

    func wasPutBack(_ file: URL, created: Date, changed: Date) -> Bool {
        guard isRestore, let added = Self.added(file) else { return false }
        return added > max(created, changed).addingTimeInterval(MediaSweep.minimumAge)
    }

    private static func added(_ file: URL) -> Date? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        var answer = [UInt8](repeating: 0, count: 4 + MemoryLayout<timespec>.size)
        let size = answer.count
        guard
            getattrlist(file.path, &attributes, &answer, size, UInt32(FSOPT_NOFOLLOW)) == 0,
            answer.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == UInt32(size)
        else { return nil }
        let time = answer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 4, as: timespec.self)
        }
        return time.tv_sec > 0 ? Date(time) : nil
    }
}

package struct EarlierHistory {
    package static let backupDays = 30
    private static let longestRecording: TimeInterval = 10 * 60

    let database: RecallDatabase
    let folder: MediaFolder
    private let start: HistoryStart?

    package init(database: RecallDatabase, folder: MediaFolder) {
        self.database = database
        self.folder = folder
        start = HistoryStart.ofItsRecordings(database.fileURL, in: folder.dataDirectory)
    }

    package var startedAt: Date? { start?.date }
    package var beganWithRestore: Bool { start?.isRestore ?? false }
    package var dataDirectory: URL { folder.dataDirectory }

    package func recordings() throws -> [EarlierRecording] { try files().recordings }

    package func files() throws -> HistoryFiles {
        let known = try database.mediaFilePaths()
        let paths = MediaSweep.files(under: folder.root)
        let all = Set(paths)
        let sweep = MediaSweep(database: database, mediaFolder: folder)
        var files = HistoryFiles()
        for path in paths {
            let url = folder.root.appendingPathComponent(path)
            guard let info = Self.status(of: url) else { continue }
            let file = "\(MediaFolder.folderName)/\(path)"
            if !known.contains(file), !sweep.isPending(path, among: all),
                let earlier = recording(
                    at: url,
                    path: path,
                    info: info,
                    owner: file,
                    mediaFile: file
                )
            {
                files.recordings.append(earlier)
                continue
            }
            files.count(path, info)
        }
        let prefix = "\(MediaFolder.folderName)/"
        for file in known where file.hasPrefix(prefix) {
            let path = String(file.dropFirst(prefix.count))
            guard !all.contains(path),
                let info = Self.status(of: folder.root.appendingPathComponent(path)),
                info.st_mode & S_IFMT == S_IFREG
            else { continue }
            files.count(path, info)
        }
        let coverage = CoverageFiles(dataDirectory: folder.dataDirectory).folder.root
        for path in MediaSweep.files(under: coverage) {
            let url = coverage.appendingPathComponent(path)
            guard let info = Self.status(of: url) else { continue }
            let owner = CoverageFiles.witness(forStored: path)
            if !(owner.map(known.contains) ?? false),
                let earlier = recording(at: url, path: path, info: info, owner: owner)
            {
                files.recordings.append(earlier)
            } else {
                files.videoBytes += Int64(info.st_size)
            }
        }
        return files
    }

    private static func status(of url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info : nil
    }

    package func keepsBackup(from date: Date, now: Date) -> Bool {
        guard let startedAt else { return false }
        return date < startedAt
            && now < startedAt.addingTimeInterval(Double(Self.backupDays) * 24 * 60 * 60)
    }

    func hasUnlistedFilesOfItsOwn() -> Bool {
        [folder.root, CoverageFiles(dataDirectory: folder.dataDirectory).folder.root].contains {
            root in
            MediaSweep.files(under: root).contains { path in
                !(path as NSString).lastPathComponent.hasPrefix(".")
                    && !holds(root.appendingPathComponent(path), path: path)
            }
        }
    }

    package func hasUnlistedHistory(
        beforeListing: (URL) throws -> Void = { _ in }
    ) throws -> Bool {
        guard let startedAt else { throw CocoaError(.fileReadUnknown) }
        let copies = try DatabaseUpgrade.listBackups(in: dataDirectory)
        if copies.contains(where: { $0.date < startedAt }) { return true }
        let own = Set(["", "-wal", "-shm", "-journal", DatabaseUpgrade.progressSuffix])
        let known = Set(own.map { RecallDatabase.fileName + $0 } + copies.map(\.name))
        for name in try Self.names(in: dataDirectory)
        where Self.isDatabaseName(name) && !known.contains(name) {
            let isCopyPart = ["-wal", "-shm"].contains { suffix in
                name.hasSuffix(suffix) && known.contains(String(name.dropLast(suffix.count)))
            }
            guard isCopyPart else { throw CocoaError(.fileReadUnknown) }
        }
        return try Self.hasFile(in: dataDirectory, beforeListing) { url, path, info in
            Self.isRecording(path) || recording(at: url, path: path, info: info, owner: nil) != nil
        }
    }

    package static func isHistoryLeft(in dataDirectory: URL) throws -> Bool {
        guard let folder = try presentStatus(of: dataDirectory) else { return false }
        let coverage = CoverageFiles(dataDirectory: dataDirectory).folder
        let inner = [
            MediaFolder(dataDirectory: dataDirectory).root, coverage.dataDirectory, coverage.root,
        ]
        guard folder.st_mode & S_IFMT != S_IFLNK else { throw CocoaError(.fileReadUnknown) }
        let databases = try names(in: dataDirectory).filter(isDatabaseName)
        if databases.contains(where: { $0.hasPrefix(RecallDatabase.fileName) }) { return true }
        for url in inner {
            guard let info = try presentStatus(of: url) else { continue }
            guard info.st_mode & S_IFMT != S_IFLNK else { throw CocoaError(.fileReadUnknown) }
        }
        if try hasFile(in: dataDirectory, { _ in }, where: { _, path, _ in isRecording(path) }) {
            return true
        }
        guard databases.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return false
    }

    private static func isDatabaseName(_ name: String) -> Bool {
        name.contains(".db") && !name.hasSuffix(".lock")
    }

    private static func isRecording(_ path: String) -> Bool {
        path.hasSuffix(".\(EncryptedFileFormat.fileExtension)")
    }

    private static func hasFile(
        in dataDirectory: URL,
        _ beforeListing: (URL) throws -> Void,
        where matches: (URL, String, stat) -> Bool
    ) throws -> Bool {
        let coverage = CoverageFiles(dataDirectory: dataDirectory).folder
        if try presentStatus(of: coverage.dataDirectory) != nil {
            _ = try names(in: coverage.dataDirectory)
        }
        return try [MediaFolder(dataDirectory: dataDirectory).root, coverage.root].contains {
            guard try presentStatus(of: $0) != nil else { return false }
            return try hasFile(under: $0, path: "", beforeListing, where: matches)
        }
    }

    private static func hasFile(
        under directory: URL,
        path: String,
        _ beforeListing: (URL) throws -> Void,
        where matches: (URL, String, stat) -> Bool
    ) throws -> Bool {
        try beforeListing(directory)
        for name in try names(in: directory) where !name.hasPrefix(".") {
            let url = directory.appendingPathComponent(name)
            let inner = path.isEmpty ? name : "\(path)/\(name)"
            guard let info = try presentStatus(of: url) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                if try hasFile(under: url, path: inner, beforeListing, where: matches) {
                    return true
                }
            case S_IFREG: if matches(url, inner, info) { return true }
            case S_IFLNK: throw CocoaError(.fileReadUnknown)
            default: continue
            }
        }
        return false
    }

    private static func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    private static func presentStatus(of url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        let code = errno
        guard code == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return nil
    }

    package func remove(_ recording: EarlierRecording) throws -> Bool {
        try UnsavedMedia.removeIfLoose(recording.url) {
            try recording.owner.map { try !database.isMediaSaved($0) } ?? true
        }
    }

    func holds(_ url: URL, path: String) -> Bool {
        guard let info = Self.status(of: url) else { return false }
        return recording(at: url, path: path, info: info, owner: nil) != nil
    }

    private func recording(
        at url: URL,
        path: String,
        info: stat,
        owner: String?,
        mediaFile: String? = nil
    ) -> EarlierRecording? {
        let name = (path as NSString).lastPathComponent
        guard !name.hasPrefix("."), !PendingMediaRows.isSidecar(path) else { return nil }
        let created = Date(info.st_birthtimespec)
        let changed = Date(info.st_mtimespec)
        let parts = path.split(separator: "/").map(String.init)
        let day = parts.count == 3 ? parts[1] : nil
        if let start, !start.isAfter(created: created, changed: changed, day: day),
            !start.wasPutBack(url, created: created, changed: changed)
        {
            return nil
        }
        let time = Self.time(created: created, changed: changed, day: day)
        return EarlierRecording(
            url: url,
            kind: parts.first == MediaKind.audio.rawValue ? .audio : .video,
            bytes: Int64(info.st_size),
            started: time.started,
            ended: time.ended,
            isPlayable: parts.first != CoverageFiles.pageKind,
            mediaFile: mediaFile,
            owner: owner
        )
    }

    private static func time(created: Date, changed: Date, day: String?) -> (
        started: Date, ended: Date
    ) {
        if let end = day.flatMap(MediaFolder.end(ofDay:)),
            min(created, changed) > end.addingTimeInterval(HistoryStart.widestTimeZoneGap)
        {
            return (end.addingTimeInterval(-25 * 60 * 60), end)
        }
        return (min(created, changed).addingTimeInterval(-longestRecording), changed)
    }
}

extension Date {
    fileprivate init(_ time: timespec) {
        self.init(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }
}
