import Foundation
import RecallStorage

struct StorageSnapshot: Equatable, Sendable {
    static let lowSpaceThreshold: Int64 = 10_000_000_000

    let database: Int64
    let video: Int64
    let audio: Int64
    let available: Int64?

    var total: Int64 { database + video + audio }

    var lowSpace: Bool {
        guard let available else { return false }
        return available < Self.lowSpaceThreshold
    }

    @concurrent
    static func measure(in directory: URL) async throws -> Self {
        let media = directory.appendingPathComponent(MediaFolder.folderName, isDirectory: true)
        let database = try ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
            let file = directory.appendingPathComponent(RecallDatabase.fileName + suffix)
            return total + (try fileSize(file))
        }
        let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Self(
            database: database + DatabaseUpgrade.backupBytes(in: directory),
            video: try mediaBytes(in: media, kind: .video)
                + CoverageRetention.bytes(in: MediaFolder(dataDirectory: directory)),
            audio: try mediaBytes(in: media, kind: .audio),
            available: capacity?.volumeAvailableCapacity.map(Int64.init)
        )
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let bytes = values.fileSize else {
                throw CocoaError(.fileReadUnknown)
            }
            return Int64(bytes)
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
    }

    private static func mediaBytes(in media: URL, kind: MediaKind) throws -> Int64 {
        let folder = media.appendingPathComponent(kind.rawValue, isDirectory: true)
        do {
            for directory in [media, folder] {
                let values = try directory.resourceValues(forKeys: [
                    .isDirectoryKey, .isSymbolicLinkKey,
                ])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadUnknown)
                }
            }
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
        var failed = false
        guard
            let files = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                errorHandler: { _, _ in
                    failed = true
                    return false
                }
            )
        else { throw CocoaError(.fileReadUnknown) }
        var total: Int64 = 0
        for case let file as URL in files {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true, let bytes = values.fileSize {
                total += Int64(bytes)
            }
        }
        guard !failed else { throw CocoaError(.fileReadUnknown) }
        return total
    }
}
