import CryptoKit
import Foundation
import RecallCore

package struct CoverageFiles: Equatable, Sendable {
    package static let folderName = "coverage"
    package static let inFlightAllowance: TimeInterval = 120
    static let pageKind = "page"
    static let localKind = "local"
    static let pageExtension = "cov"

    package let dataDirectory: URL

    package init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    package var folder: MediaFolder {
        MediaFolder(
            dataDirectory: dataDirectory.appendingPathComponent(Self.folderName, isDirectory: true)
        )
    }

    package static func pagePath(forWitness file: String) -> String? {
        guard let name = WitnessName(file) else { return nil }
        let leaf = "\(name.id).\(pageExtension).\(EncryptedFileFormat.fileExtension)"
        return [MediaFolder.folderName, pageKind, name.day, leaf].joined(separator: "/")
    }

    package static func localPath(forWitness file: String) -> String? {
        guard let name = WitnessName(file) else { return nil }
        let leaf = "\(name.id).mp4.\(EncryptedFileFormat.fileExtension)"
        return [MediaFolder.folderName, localKind, name.day, leaf].joined(separator: "/")
    }

    package static func witness(forLocalMovie file: String) -> String? {
        let prefix = MediaFolder.folderName + "/"
        guard file.hasPrefix(prefix) else { return nil }
        return witness(forStored: String(file.dropFirst(prefix.count)))
    }

    static func witness(forStored path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let id = parts[2].split(separator: ".").first else { return nil }
        let leaf = "\(id).mp4.\(EncryptedFileFormat.fileExtension)"
        let witness = [MediaFolder.folderName, MediaKind.video.rawValue, parts[1], leaf]
            .joined(separator: "/")
        guard WitnessName(witness) != nil else { return nil }
        let page = "\(id).\(pageExtension).\(EncryptedFileFormat.fileExtension)"
        switch parts[0] {
        case pageKind: return parts[2] == page ? witness : nil
        case localKind: return parts[2] == leaf ? witness : nil
        default: return nil
        }
    }

    @discardableResult
    package func discard(witnesses files: [String]) -> Int {
        var removed = 0
        for file in files {
            defer { UnsavedMedia.settle(file) }
            let paths = [Self.pagePath(forWitness: file), Self.localPath(forWitness: file)]
            for path in paths.compactMap({ $0 }) {
                guard let url = try? folder.url(for: path) else { continue }
                if (try? PendingMediaRows.unlinkPending(url)) == true { removed += 1 }
            }
        }
        return removed
    }

    func reap(
        keeping known: Set<String>,
        olderThan cutoff: Date,
        sparing spared: DateInterval? = nil,
        isEarlier: (URL, String) -> Bool,
        isSaved: (String) throws -> Bool
    ) -> (removed: Int, errors: [String]) {
        var removed = 0
        var errors: [String] = []
        let root = folder.root
        for path in MediaSweep.files(under: root) {
            let witness = Self.witness(forStored: path)
            if let witness, known.contains(witness) { continue }
            let url = root.appendingPathComponent(path)
            guard !isEarlier(url, path) else { continue }
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let changed = attributes?[.modificationDate] as? Date, changed < cutoff,
                spared?.contains(changed) != true
            else { continue }
            do {
                let gone = try UnsavedMedia.removeIfLoose(url) {
                    try witness.map { try !isSaved($0) } ?? true
                }
                if gone { removed += 1 }
            } catch {
                errors.append("coverage file: \(error)")
            }
        }
        return (removed, errors)
    }

    @discardableResult
    package func purgeAll() -> Int {
        var removed = 0
        let root = folder.root
        for path in MediaSweep.files(under: root)
        where (try? PendingMediaRows.unlinkPending(root.appendingPathComponent(path))) == true {
            removed += 1
        }
        return removed
    }
}

struct WitnessName: Equatable {
    let day: String
    let id: String

    init?(_ file: String) {
        let parts = file.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == MediaFolder.folderName,
            parts[1] == MediaKind.video.rawValue
        else { return nil }
        let day = parts[2].utf8
        let shape =
            day.count == 10
            && day.enumerated().allSatisfy { index, byte in
                index == 4 || index == 7 ? byte == 45 : (48...57).contains(byte)
            }
        guard shape, let id = parts[3].split(separator: ".").first,
            UUID(uuidString: String(id)) != nil,
            parts[3] == "\(id).mp4.\(EncryptedFileFormat.fileExtension)"
        else { return nil }
        self.day = parts[2]
        self.id = String(id)
    }
}

enum PageRead: Equatable {
    case none
    case unreadable
    case page(CoveragePage)
}

package struct CoverageStore: Sendable {
    package let main: EncryptedFileStore
    package let sealed: EncryptedFileStore
    let paths: CoverageFiles

    package init(main: EncryptedFileStore) throws {
        self.main = main
        paths = CoverageFiles(dataDirectory: main.folder.dataDirectory)
        sealed = try EncryptedFileStore(
            dataDirectory: paths.folder.dataDirectory,
            key: main.key.withUnsafeBytes { Data($0) },
            chunkSize: main.chunkSize,
            playbackFolder: main.playbackFolder
        )
    }

    func write(_ page: CoveragePage, holdingFor witness: String? = nil) throws {
        var page = page.fittingWitnesses()
        try page.check()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(page)
        if data.count > CoverageLimits.maxPageBytes, page.hasWitness {
            page = page.withoutWitnesses()
            data = try encoder.encode(page)
        }
        guard data.count <= CoverageLimits.maxPageBytes else { throw CoverageProblem.overLimit }
        try makeRoot()
        try sealed.write(data, at: page.path, holdingFor: witness)
    }

    func write(movie: Data, at path: String, holdingFor witness: String) throws {
        try makeRoot()
        try sealed.write(movie, at: path, holdingFor: witness)
    }

    private func makeRoot() throws {
        try FileManager.default.createDirectory(
            at: sealed.folder.dataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func page(forWitness file: String) -> PageRead {
        guard let path = CoverageFiles.pagePath(forWitness: file),
            let url = try? sealed.folder.url(for: path)
        else { return .none }
        let size: Int
        do {
            size = try EncryptedFileStore.size(of: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .none
        } catch {
            return .unreadable
        }
        let overhead = EncryptedFileFormat.headerSize + 4096
        guard size <= CoverageLimits.maxPageBytes + overhead,
            let data = try? sealed.read(path), data.count <= CoverageLimits.maxPageBytes,
            let page = try? JSONDecoder().decode(CoveragePage.self, from: data),
            page.path == path, (try? page.check()) != nil
        else { return .unreadable }
        return .page(page)
    }

    static func digest(of url: URL) throws -> (bytes: Int, sha256: Data) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        var bytes = 0
        while let piece = try input.read(upToCount: 1 << 20), !piece.isEmpty {
            hash.update(data: piece)
            bytes += piece.count
        }
        return (bytes, Data(hash.finalize()))
    }

    static func hex(_ digest: Data) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func data(hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        var data = Data(capacity: bytes.count / 2)
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard
                let byte = UInt8(
                    String(decoding: bytes[index...index + 1], as: UTF8.self),
                    radix: 16
                )
            else { return nil }
            data.append(byte)
        }
        return data
    }
}

package struct LocalOnlyMaterial: Hashable, Sendable {
    package var endedAt: Date
    package var files: [String]
    package var bytes: Int64
}

package struct CoverageExpiry: Equatable, Sendable {
    package var removed = 0
    package var bytes: Int64 = 0
    package var errors: [String] = []
}

package struct CoverageRetention: Sendable {
    private let database: RecallDatabase
    private let main: MediaFolder
    private let paths: CoverageFiles

    package init(database: RecallDatabase, folder: MediaFolder) {
        self.database = database
        main = folder
        paths = CoverageFiles(dataDirectory: folder.dataDirectory)
    }

    package static func bytes(in folder: MediaFolder) -> Int64 {
        let root = CoverageFiles(dataDirectory: folder.dataDirectory).folder.root
        return MediaSweep.files(under: root).reduce(0) { total, path in
            total
                + Int64((try? EncryptedFileStore.size(of: root.appendingPathComponent(path))) ?? 0)
        }
    }

    package func localOnly(endedBefore cutoff: Date) throws -> [LocalOnlyMaterial] {
        try witnesses(endedBefore: cutoff).map(\.material)
    }

    package func expire(endedBefore cutoff: Date) throws -> CoverageExpiry {
        var expiry = CoverageExpiry()
        for (segment, material) in try witnesses(endedBefore: cutoff) {
            guard let id = segment.id else { continue }
            do {
                let deleted = try database.inTransaction {
                    try database.video.deleteSegment(id: id, matchingFile: segment.file)
                }
                guard deleted != nil else { continue }
                expiry.removed += 1
                expiry.bytes += material.bytes
            } catch {
                expiry.errors.append("coverage expiry: \(error)")
            }
        }
        return expiry
    }

    @discardableResult
    package func dropPages(of movie: String) -> Int {
        guard let page = CoverageFiles.pagePath(forWitness: movie),
            let url = try? paths.folder.url(for: page),
            (try? PendingMediaRows.unlinkPending(url)) == true
        else { return 0 }
        return 1
    }

    private func witnesses(endedBefore cutoff: Date) throws
        -> [(segment: VideoSegment, material: LocalOnlyMaterial)]
    {
        var found: [(segment: VideoSegment, material: LocalOnlyMaterial)] = []
        for segment in try database.video.segments(from: .distantPast, to: cutoff)
        where segment.endedAt < cutoff {
            guard let page = CoverageFiles.pagePath(forWitness: segment.file),
                let local = CoverageFiles.localPath(forWitness: segment.file),
                Self.size(of: segment.file, in: main) == nil
            else { continue }
            let movieBytes = Self.size(of: local, in: paths.folder)
            let pageBytes = Self.size(of: page, in: paths.folder)
            guard movieBytes != nil || (segment.bytes == 0 && pageBytes != nil) else { continue }
            var files: [String] = []
            if movieBytes != nil { files.append(local) }
            if pageBytes != nil { files.append(page) }
            found.append(
                (
                    segment,
                    LocalOnlyMaterial(
                        endedAt: segment.endedAt,
                        files: files,
                        bytes: Int64(movieBytes ?? 0) + Int64(pageBytes ?? 0)
                    )
                )
            )
        }
        return found.sorted { $0.segment.endedAt < $1.segment.endedAt }
    }

    private static func size(of file: String, in folder: MediaFolder) -> Int? {
        guard let url = try? folder.url(for: file) else { return nil }
        return try? EncryptedFileStore.size(of: url)
    }
}
