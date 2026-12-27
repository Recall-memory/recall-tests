import Darwin
import Foundation
import RecallCore

public struct PendingFrame: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var offsetMilliseconds: Int

    public init(capturedAt: Date, offsetMilliseconds: Int) {
        self.capturedAt = capturedAt
        self.offsetMilliseconds = offsetMilliseconds
    }
}

public enum MediaRow: Codable, Equatable, Sendable {
    case audio(AudioSegment)
    case video(VideoSegment, frames: [PendingFrame])

    var file: String {
        switch self {
        case .audio(let segment): segment.file
        case .video(let segment, _): segment.file
        }
    }

    var bytes: Int {
        switch self {
        case .audio(let segment): segment.bytes
        case .video(let segment, _): segment.bytes
        }
    }

    func overlaps(from start: Date, to end: Date) -> Bool {
        switch self {
        case .audio(let segment): segment.startedAt < end && segment.endedAt > start
        case .video(let segment, _): segment.startedAt < end && segment.endedAt > start
        }
    }
}

public struct MediaRecoveryReport: Equatable, Sendable {
    public var recovered = 0
    public var lost = 0
    public var unread = 0
    public var errors: [String] = []

    public init(recovered: Int = 0, lost: Int = 0, unread: Int = 0, errors: [String] = []) {
        self.recovered = recovered
        self.lost = lost
        self.unread = unread
        self.errors = errors
    }
}

public enum PendingMediaRows {
    public static let momentLinkAllowance: TimeInterval = 2
    static let suffix = ".row"

    static let longestDoubt: TimeInterval = 10 * 60

    @discardableResult
    package static func discardEach(
        in folder: MediaFolder,
        from start: Date,
        to end: Date,
        readingWith store: (() throws -> EncryptedFileStore)?
    ) -> Int {
        let root = folder.dataDirectory.appendingPathComponent(
            MediaFolder.folderName,
            isDirectory: false
        )
        let listed = try? deletionFiles(under: root, writtenSince: start, before: end) {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []
        }
        guard let files = listed else { return 0 }
        let encrypted = try? store?()
        var recent = files.recent
        for (path, sidecar) in waiting(files.later, among: files.paths) {
            let covers =
                encrypted.flatMap { try? note(at: sidecar, in: $0) }?
                .overlaps(from: start, to: end)
                ?? (modified(root.appendingPathComponent(path)).map {
                    $0 < end.addingTimeInterval(longestDoubt)
                } ?? true)
            if covers { recent.insert(path) }
        }
        let targets = discardTargets(
            paths: files.paths,
            isRecent: recent.contains,
            deleting: [],
            validate: { _ in }
        ) { [] }
        return targets.filter { path in
            (try? unlinkPending(root.appendingPathComponent(path))) == true
        }.count
    }

    public static func keep(_ row: MediaRow, in files: EncryptedFileStore) throws {
        let data = try JSONEncoder().encode(row)
        try files.write(data, at: sidecarPath(for: row.file))
        UnsavedMedia.settle(row.file)
    }

    @discardableResult
    public static func keepOrRecordLoss(_ row: MediaRow, in files: EncryptedFileStore) -> Bool {
        do {
            try keep(row, in: files)
            return true
        } catch {
            UnsavedMedia.settle(row.file)
            MediaLossLog(dataDirectory: files.folder.dataDirectory).record(1, at: Date())
            return false
        }
    }

    package static func discard(_ file: String, in files: EncryptedFileStore) throws {
        let row = Result { try files.delete(sidecarPath(for: file)) }
        try files.delete(file)
        try row.get()
    }

    public static func recover(
        into database: RecallDatabase,
        files: EncryptedFileStore,
        busyRetry: BusyRetry = .standard,
        now: Date = Date()
    ) -> MediaRecoveryReport {
        var report = MediaRecoveryReport()
        let trial = RecoveryTrial(of: database)
        for sidecar in sidecars(in: files.folder) {
            recover(
                sidecar,
                into: database,
                files: files,
                busyRetry: busyRetry,
                trial: trial,
                &report
            )
        }
        if report.lost > 0 {
            MediaLossLog(dataDirectory: files.folder.dataDirectory).record(report.lost, at: now)
        }
        return report
    }

    package static func audio(
        startedFrom start: Date,
        to end: Date,
        in files: EncryptedFileStore
    ) -> [AudioSegment] {
        let days = Set(
            [start, end].map { MediaFolder.day(kind: .audio, date: $0) }
        )
        return days.flatMap { day -> [AudioSegment] in
            let folder = files.folder.dataDirectory.appendingPathComponent(day)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter(isSidecar).compactMap { name -> AudioSegment? in
                guard case .audio(let clip)? = try? note(at: "\(day)/\(name)", in: files),
                    clip.startedAt >= start, clip.startedAt < end
                else { return nil }
                return clip
            }
        }
    }

    package static func audioFiles(
        writtenSince start: Date,
        until end: Date,
        in files: EncryptedFileStore
    ) -> [String] {
        let days = Set(
            [start.addingTimeInterval(-86_400), start, end, end.addingTimeInterval(86_400)].map {
                MediaFolder.day(kind: .audio, date: $0)
            }
        )
        return days.flatMap { day -> [String] in
            let folder = files.folder.dataDirectory.appendingPathComponent(day)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { name in
                !name.hasPrefix(".") && name.hasSuffix(".\(EncryptedFileFormat.fileExtension)")
                    && (modified(folder.appendingPathComponent(name)) ?? .distantFuture) >= start
            }.map { "\(day)/\($0)" }
        }
    }

    public static func count(in folder: MediaFolder) -> Int {
        sidecars(in: folder).count
    }

    public static func discard(in folder: MediaFolder, writtenSince start: Date) -> Int {
        let targets = discardTargets(
            paths: MediaSweep.files(under: folder.root),
            isRecent: {
                (modified(folder.root.appendingPathComponent($0)) ?? .distantFuture) >= start
            },
            deleting: [],
            validate: { _ in }
        ) { [] }
        var removed = 0
        for path in targets
        where (try? unlinkPending(folder.root.appendingPathComponent(path))) == true {
            removed += 1
        }
        return removed
    }

    static func unlinkPending(_ url: URL) throws -> Bool {
        guard Darwin.unlink(url.path) != 0 else { return true }
        let code = errno
        guard code != ENOENT else { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func discard(
        in folder: MediaFolder,
        writtenSince start: Date,
        before end: Date,
        deleting: Set<String>,
        reading store: (() throws -> EncryptedFileStore)? = nil,
        remove: (URL) throws -> Bool,
        preserving savedFiles: () throws -> Set<String>
    ) throws -> (removed: Int, unread: [String]) {
        let root = folder.dataDirectory.appendingPathComponent(
            MediaFolder.folderName,
            isDirectory: false
        )
        let files = try deletionFiles(under: root, writtenSince: start, before: end)
        var recent = files.recent
        var unread: [String] = []
        let unclear = waiting(files.later, among: files.paths)
        if let store, !unclear.isEmpty {
            let encrypted = try store()
            for (path, sidecar) in unclear {
                do {
                    if try note(at: sidecar, in: encrypted).overlaps(from: start, to: end) {
                        recent.insert(path)
                    }
                } catch {
                    if !isAbsent(sidecar, in: folder) { unread.append(path) }
                }
            }
        }
        let targets = try discardTargets(
            paths: files.paths,
            isRecent: recent.contains,
            deleting: deleting,
            validate: { siblings in
                if siblings.count > 1 { throw POSIXError(.EINVAL) }
            },
            preserving: savedFiles
        )
        guard files.locked.isDisjoint(with: targets) else { throw POSIXError(.EPERM) }
        var removed = 0
        for path in targets {
            if try remove(root.appendingPathComponent(path)) { removed += 1 }
        }
        return (removed, unread.sorted())
    }

    private static func waiting(_ later: Set<String>, among paths: [String])
        -> [(path: String, sidecar: String)]
    {
        let prefix = "\(MediaFolder.folderName)/"
        let pending = Set(paths.filter(isSidecar).map { prefix + $0 })
        return later.compactMap { path in
            guard !(path as NSString).lastPathComponent.hasPrefix(".") else { return nil }
            let sidecar = sidecarPath(for: prefix + path)
            return pending.contains(sidecar) ? (path, sidecar) : nil
        }
    }

    typealias DeletionFiles = (
        paths: [String], recent: Set<String>, later: Set<String>, locked: Set<String>
    )

    static func deletionFiles(
        under root: URL,
        writtenSince start: Date,
        before end: Date,
        relistings: Int = 5,
        names: (URL) throws -> [String] = {
            try FileManager.default.contentsOfDirectory(atPath: $0.path)
        }
    ) throws -> DeletionFiles {
        var entry = stat()
        if lstat(root.path, &entry) != 0 && errno == ENOENT { return ([], [], [], []) }
        var left = relistings
        while true {
            do {
                return try listing(under: root, writtenSince: start, before: end, names)
            } catch let error where left > 0 && isMissing(error) {
                left -= 1
            }
        }
    }

    private static func isMissing(_ error: any Error) -> Bool {
        switch error {
        case CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT: true
        default: false
        }
    }

    private static func listing(
        under root: URL,
        writtenSince start: Date,
        before end: Date,
        _ names: (URL) throws -> [String]
    ) throws -> DeletionFiles {
        var paths: [String] = []
        var recent: Set<String> = []
        var later: Set<String> = []
        var locked: Set<String> = []
        let protectedFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        var remaining = [""]
        while let path = remaining.popLast() {
            let url = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: false)
            var entry = stat()
            guard lstat(url.path, &entry) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let kind = entry.st_mode & S_IFMT
            if kind == S_IFDIR {
                for name in try names(url) {
                    remaining.append(path.isEmpty ? name : "\(path)/\(name)")
                }
            } else if path.isEmpty {
                throw POSIXError(.ENOTDIR)
            } else if kind == S_IFREG {
                paths.append(path)
                if entry.st_flags & protectedFlags != 0 { locked.insert(path) }
                let stamp = entry.st_mtimespec
                let time = Double(stamp.tv_sec) + Double(stamp.tv_nsec) / 1_000_000_000
                if end != .distantFuture && time >= end.timeIntervalSince1970 {
                    later.insert(path)
                } else if time >= start.timeIntervalSince1970 {
                    recent.insert(path)
                }
            }
        }
        return (paths, recent, later, locked)
    }

    private static func discardTargets(
        paths: [String],
        isRecent: (String) -> Bool,
        deleting: Set<String>,
        validate: ([String]) throws -> Void,
        preserving savedFiles: () throws -> Set<String>
    ) rethrows -> [String] {
        let pending = Set(paths.filter(isSidecar))
        guard !pending.isEmpty else { return [] }
        let saved = try savedFiles().union(deleting)
        let retiring = Set(deleting.map { sidecarPath(for: $0) })
        var grouped: [String: [String]] = [:]
        for path in paths where !(path as NSString).lastPathComponent.hasPrefix(".") {
            let relative = "\(MediaFolder.folderName)/\(path)"
            let sidecar = String(
                sidecarPath(for: relative).dropFirst(MediaFolder.folderName.count + 1)
            )
            if pending.contains(sidecar) {
                grouped[sidecar, default: []].append(path)
            }
        }
        var targets: [String] = []
        for sidecar in pending {
            let siblings = grouped[sidecar] ?? []
            let recent = siblings.contains(where: isRecent)
            guard recent || retiring.contains("\(MediaFolder.folderName)/\(sidecar)") else {
                continue
            }
            try validate(siblings)
            if recent {
                for path in siblings where !saved.contains("\(MediaFolder.folderName)/\(path)") {
                    targets.append(path)
                }
            }
            targets.append(sidecar)
        }
        return targets
    }

    private static func modified(_ url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.modificationDate] as? Date
    }

    static func sidecarPath(for file: String) -> String {
        let folder = (file as NSString).deletingLastPathComponent
        let name = (file as NSString).lastPathComponent
        let id = name.split(separator: ".").first.map(String.init) ?? name
        return "\(folder)/.\(id)\(suffix)"
    }

    static func isSidecar(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix(".") && !name.hasPrefix("._") && name.hasSuffix(suffix)
            && !name.hasSuffix(".partial")
    }

    static func mediaName(forSidecar path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return String(name.dropFirst().dropLast(suffix.count)) + "."
    }

    private static func sidecars(in folder: MediaFolder) -> [String] {
        MediaSweep.files(under: folder.root).filter(isSidecar).sorted().map {
            "\(MediaFolder.folderName)/\($0)"
        }
    }

    private static func recover(
        _ sidecar: String,
        into database: RecallDatabase,
        files: EncryptedFileStore,
        busyRetry: BusyRetry,
        trial: RecoveryTrial,
        _ report: inout MediaRecoveryReport
    ) {
        let row: MediaRow
        do {
            row = try note(at: sidecar, in: files)
        } catch {
            guard !isAbsent(sidecar, in: files.folder) else { return }
            guard let media = mediaPath(forSidecar: sidecar),
                isGone(media, in: files, keyIsRight: false)
            else {
                report.unread += 1
                return
            }
            return giveUp(sidecar, in: files, &report)
        }
        let identity: FileIdentity
        do {
            identity = try intactIdentity(of: row, in: files)
        } catch {
            guard isGone(error, keyIsRight: true) else {
                report.unread += 1
                return
            }
            return giveUp(sidecar, in: files, &report)
        }
        do {
            let saved = try busyRetry.run {
                try trial.run(row)
                return try database.inTransaction {
                    guard try !database.mediaFilePaths().contains(row.file) else { return true }
                    guard isUnchanged(sidecar, row, identity, in: files) else { return false }
                    try database.insert(row)
                    return true
                }
            }
            guard saved else {
                if !isAbsent(sidecar, in: files.folder) { report.unread += 1 }
                return
            }
            try files.delete(sidecar)
            report.recovered += 1
        } catch {
            report.errors.append("\(row.file): \(error)")
        }
    }

    private static func note(at sidecar: String, in files: EncryptedFileStore) throws -> MediaRow {
        let row = try JSONDecoder().decode(MediaRow.self, from: files.read(sidecar))
        guard sidecarPath(for: row.file) == sidecar else {
            throw EncryptedFileError.invalidPath(row.file)
        }
        return row
    }

    private static func giveUp(
        _ sidecar: String,
        in files: EncryptedFileStore,
        _ report: inout MediaRecoveryReport
    ) {
        do {
            if try unlinkPending(files.folder.url(for: sidecar)) { report.lost += 1 }
        } catch {
            report.errors.append("\(sidecar): \(error)")
        }
    }

    private static func isGone(
        _ media: String,
        in files: EncryptedFileStore,
        keyIsRight: Bool
    ) -> Bool {
        do {
            try files.forEachChunk(of: media) { _ in }
            return false
        } catch {
            return isGone(error, keyIsRight: keyIsRight)
        }
    }

    private static func isGone(_ error: any Error, keyIsRight: Bool) -> Bool {
        switch error {
        case EncryptedFileError.notEncryptedFile, EncryptedFileError.truncated: true
        case EncryptedFileError.damaged: keyIsRight
        case CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT: true
        default: false
        }
    }

    static func isAbsent(_ path: String, in folder: MediaFolder) -> Bool {
        guard let url = try? folder.url(for: path) else { return false }
        var entry = stat()
        return lstat(url.path, &entry) != 0 && errno == ENOENT
    }

    static func mediaPath(forSidecar path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, isSidecar(path), let kind = MediaKind(rawValue: parts[1]) else {
            return nil
        }
        let plain = kind == .audio ? "m4a" : "mp4"
        let name = mediaName(forSidecar: path) + "\(plain).\(EncryptedFileFormat.fileExtension)"
        return (parts.dropLast() + [name]).joined(separator: "/")
    }

    private static func intactIdentity(of row: MediaRow, in files: EncryptedFileStore) throws
        -> FileIdentity
    {
        let identity = try FileIdentity(of: row.file, in: files.folder)
        guard identity.bytes == row.bytes else { throw EncryptedFileError.truncated }
        try files.forEachChunk(of: row.file) { _ in }
        return identity
    }

    private static func isUnchanged(
        _ sidecar: String,
        _ row: MediaRow,
        _ identity: FileIdentity,
        in files: EncryptedFileStore
    ) -> Bool {
        guard let kept = try? JSONDecoder().decode(MediaRow.self, from: files.read(sidecar))
        else { return false }
        return kept == row && (try? FileIdentity(of: row.file, in: files.folder)) == identity
    }
}

private final class RecoveryTrial {
    private struct Undone: Error {}

    private let database: RecallDatabase
    private var other: RecallDatabase?

    init(of database: RecallDatabase) { self.database = database }

    func run(_ row: MediaRow) throws {
        do {
            let other = try other ?? RecallDatabase(again: database)
            other.database.setBusyTimeout(milliseconds: 1_000)
            self.other = other
            try other.inTransaction {
                guard try !other.mediaFilePaths().contains(row.file) else { throw Undone() }
                try other.insert(row)
                throw Undone()
            }
        } catch is Undone {
            return
        } catch {
            if !BusyRetry.isBusy(error) { other = nil }
            throw error
        }
    }
}

private struct FileIdentity: Equatable {
    let number: UInt64
    let bytes: Int
    let modified: Date

    init(of relativePath: String, in folder: MediaFolder) throws {
        let url = try folder.url(for: relativePath)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            let bytes = (attributes[.size] as? NSNumber)?.intValue,
            let modified = attributes[.modificationDate] as? Date
        else { throw CocoaError(.fileReadUnknown) }
        self.number = number
        self.bytes = bytes
        self.modified = modified
    }
}

extension RecallDatabase {
    @discardableResult
    public func insert(_ row: MediaRow) throws -> MediaRow {
        switch row {
        case .audio(let segment):
            return .audio(try audioSegments.insert(segment))
        case .video(let segment, let frames):
            return .video(try insertVideo(segment, frames: frames), frames: frames)
        }
    }

    public func insertVideo(
        _ segment: VideoSegment,
        frames: [PendingFrame],
        showing copies: [UUID] = []
    ) throws -> VideoSegment {
        try database.inWriteScope {
            let shown = try moments.copyRows(copies)
            let saved = try video.insertSegment(segment)
            guard let segmentID = saved.id else { return saved }
            for frame in frames {
                let linkTime = frame.capturedAt.addingTimeInterval(
                    PendingMediaRows.momentLinkAllowance
                )
                try video.insertFrame(
                    FrameRecord(
                        capturedAt: frame.capturedAt,
                        displayID: saved.displayID,
                        videoSegmentID: segmentID,
                        offsetMilliseconds: frame.offsetMilliseconds,
                        momentRowID: try shown.last { $0.timestamp <= frame.capturedAt }?.rowID
                            ?? shown.first?.rowID ?? moments.originalRowID(atOrBefore: linkTime)
                    )
                )
            }
            return saved
        }
    }
}

public struct MediaLossLog: Sendable {
    public let url: URL

    public init(dataDirectory: URL) {
        url = dataDirectory.appendingPathComponent("media-lost.log")
    }

    public func record(_ count: Int, at date: Date) {
        let line = (0..<count).map { _ in date.ISO8601Format() }.joined(separator: "\n") + "\n"
        let data = Data(line.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            FileManager.default.createFile(
                atPath: url.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
        }
    }

    public func entries() -> [Date] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? Date(String($0), strategy: .iso8601) }
    }
}
