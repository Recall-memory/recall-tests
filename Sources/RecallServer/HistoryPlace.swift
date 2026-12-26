import Darwin
import Foundation
import RecallKit
import RecallStorage

enum HistoryPlace: Sendable {
    case database(RecallDatabase)
    case folder(HistoryFileID)

    func holds(_ directory: URL) -> Bool {
        switch self {
        case .database(let database): database.isInPlace
        case .folder(let identity): HistoryFileID(path: directory.path) == identity
        }
    }

    func replace(_ name: String, with data: Data, in directory: URL) throws {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw HistoryMoved() }
        defer { close(folder) }
        switch self {
        case .database(let database):
            guard database.isStored(in: folder) else { throw HistoryMoved() }
        case .folder(let identity):
            guard HistoryFileID(".", in: folder) == identity else { throw HistoryMoved() }
        }
        let partial = ".\(name)-\(UUID().uuidString)"
        let file = openat(
            folder,
            partial,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard renameat(folder, partial, folder, name) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlinkat(folder, partial, 0)
            throw error
        }
    }
}

extension APIError {
    static let historyMoved = APIError(
        status: 503,
        code: "history_moved",
        message: HistoryMoved().description
    )
}
