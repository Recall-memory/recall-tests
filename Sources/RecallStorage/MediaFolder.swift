import CryptoKit
import Foundation

public enum MediaKind: String, CaseIterable, Sendable {
    case audio
    case video
}

public struct MediaFolder: Equatable, Sendable {
    public static let folderName = "media"

    public let dataDirectory: URL

    public init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    public static func id(of dataDirectory: URL) -> String {
        let digest = SHA256.hash(data: Data(dataDirectory.standardizedFileURL.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public var root: URL {
        dataDirectory.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public func url(for relativePath: String) throws -> URL {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == Substring(Self.folderName), parts.count > 1,
            !relativePath.utf8.contains(0),
            !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else {
            throw EncryptedFileError.invalidPath(relativePath)
        }
        return dataDirectory.appendingPathComponent(relativePath)
    }

    public func newRelativePath(kind: MediaKind, date: Date, fileExtension: String) -> String {
        let name = "\(UUID().uuidString).\(fileExtension).\(EncryptedFileFormat.fileExtension)"
        return "\(Self.day(kind: kind, date: date))/\(name)"
    }

    static func day(kind: MediaKind, date: Date) -> String {
        [folderName, kind.rawValue, day(of: date)].joined(separator: "/")
    }

    static func day(of date: Date) -> String { dayFormatter().string(from: date) }

    static func end(ofDay day: String) -> Date? {
        dayFormatter().date(from: day).flatMap {
            Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: $0)
        }
    }

    private static func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    func createFolders(for fileURL: URL) throws {
        var folder = fileURL.deletingLastPathComponent()
        var missing: [URL] = []
        while folder.path.count > dataDirectory.path.count {
            missing.append(folder)
            folder = folder.deletingLastPathComponent()
        }
        for url in missing.reversed() {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: url.path
            )
        }
    }

    @discardableResult
    public func delete(_ relativePath: String) throws -> Bool {
        defer { UnsavedMedia.settle(relativePath) }
        return try PendingMediaRows.unlinkPending(url(for: relativePath))
    }

    func newestFileDate() -> Date? {
        [root, CoverageFiles(dataDirectory: dataDirectory).folder.root].flatMap { root in
            MediaSweep.files(under: root).compactMap { path in
                HistoryStart(of: root.appendingPathComponent(path))?.date
            }
        }.max()
    }

    public func hasFiles() -> Bool {
        MediaSweep.files(under: root).contains { path in
            !(path as NSString).lastPathComponent.hasPrefix(".")
        }
    }
}
