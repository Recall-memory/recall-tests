import Foundation
import RecallStorage

extension DriveForgetList {
    static let staleAfter: TimeInterval = 60 * 60
    private static let prefix = "\(fileName)-"
    private static let unsure = ".new"

    struct Note {
        fileprivate let directory: URL
        fileprivate let name: String
        fileprivate let files: [String]

        fileprivate var unsureURL: URL { directory.appendingPathComponent(name + unsure) }
        fileprivate var url: URL { directory.appendingPathComponent(name) }
        fileprivate var isSaved: Bool {
            [unsureURL, url].contains { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    static func prepare(_ files: [String], in directory: URL) throws -> Note? {
        guard !files.isEmpty, GoogleDriveSwitch.isOn(in: directory) else { return nil }
        let note = Note(directory: directory, name: prefix + UUID().uuidString, files: files)
        try write(Set(files), to: note.unsureURL)
        return note
    }

    static func finish(_ note: Note) throws -> Bool {
        do {
            let isQueued = try addIfEnabled(note.files, in: note.directory)
            try? FileManager.default.removeItem(at: note.unsureURL)
            return isQueued
        } catch {
            try? FileManager.default.moveItem(at: note.unsureURL, to: note.url)
            throw error
        }
    }

    static func queue(_ files: [String], noted note: Note?, in directory: URL)
        -> (isQueued: Bool, errors: [String])
    {
        do {
            let isQueued =
                try note.map { try finish($0) } ?? addIfEnabled(files, in: directory)
            guard isQueued, !canReadEverything(in: directory) else { return (isQueued, []) }
            return (false, [waitsForItsList])
        } catch {
            do {
                if note?.isSaved != true { try save(files, in: directory) }
                let waits =
                    canReadEverything(in: directory)
                    ? "\(isSaved), and tries again later" : waitsForItsList
                return (false, ["\(waits) (\(error))"])
            } catch {
                return (
                    false,
                    [
                        "copies on Google Drive: they stay there, because Recall couldn’t save "
                            + "that they have to go (\(error))"
                    ]
                )
            }
        }
    }

    private static let isSaved =
        "copies on Google Drive: Recall saved that they have to go"

    private static let waitsForItsList =
        "\(isSaved), but can’t remove them until it can read its list of removals again"

    private static func canReadEverything(in directory: URL) -> Bool {
        do {
            _ = try loadPending(in: directory)
            for url in try unsureNotes(in: directory) {
                do { _ = try read(url) } catch CocoaError.fileReadNoSuchFile { continue }
            }
            return true
        } catch {
            return false
        }
    }

    static func save(_ files: [String], in directory: URL) throws {
        guard let note = try prepare(files, in: directory) else { return }
        try? FileManager.default.moveItem(at: note.unsureURL, to: note.url)
    }

    static func discard(_ note: Note, unlessGoneFrom database: RecallDatabase) {
        guard let known = try? database.mediaFilePaths(), known.isSuperset(of: note.files) else {
            return
        }
        try? FileManager.default.removeItem(at: note.unsureURL)
    }

    package static func settle(
        in directory: URL,
        with database: RecallDatabase,
        now: Date = Date()
    ) throws {
        guard try !unsureNotes(in: directory).isEmpty else { return }
        let earlier = EarlierHistory(
            database: database,
            folder: MediaFolder(dataDirectory: directory)
        )
        let kept = Set(try earlier.recordings().compactMap(\.mediaFile))
        try ProcessLock.driveForget.held(in: directory) {
            for url in try unsureNotes(in: directory) {
                let files: Set<String>
                let saved: Date?
                do {
                    files = try read(url)
                    saved =
                        try FileManager.default.attributesOfItem(atPath: url.path)[
                            .modificationDate
                        ] as? Date
                } catch CocoaError.fileReadNoSuchFile {
                    continue
                }
                let gone = files.subtracting(try database.mediaFilePaths()).subtracting(kept)
                if !gone.isEmpty {
                    try write(gone, to: url.deletingPathExtension())
                    try? FileManager.default.removeItem(at: url)
                } else if let saved, abs(now.timeIntervalSince(saved)) > staleAfter {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    package static func hasUnsureNotes(in directory: URL) throws -> Bool {
        try !unsureNotes(in: directory).isEmpty
    }

    static func loadNotes(in directory: URL) throws -> Set<String> {
        try notes(in: directory).reduce(into: []) { names, url in
            do {
                names.formUnion(try read(url))
            } catch CocoaError.fileReadNoSuchFile {
                return
            }
        }
    }

    static func removeFromNotes(_ handled: Set<String>, in directory: URL) throws {
        for url in try notes(in: directory) {
            let current = try read(url)
            let left = current.subtracting(handled)
            if left.isEmpty {
                try FileManager.default.removeItem(at: url)
            } else if left != current {
                try write(left, to: url)
            }
        }
    }

    static func removeEveryNote(in directory: URL) {
        let every = [try? notes(in: directory), try? unsureNotes(in: directory)]
        for url in every.compactMap({ $0 }).joined() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func read(_ url: URL) throws -> Set<String> {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard text.hasSuffix("\n") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Set(text.split(separator: "\n").map(String.init))
    }

    static func write(_ files: Set<String>, to url: URL) throws {
        let lines = files.sorted().map { $0 + "\n" }.joined()
        try Data(lines.utf8).write(to: url, options: .atomic)
        try? DurableFile.sync(url)
        try? DurableFile.sync(url.deletingLastPathComponent())
    }

    private static func notes(in directory: URL) throws -> [URL] {
        try everyNote(in: directory).filter { UUID(uuidString: $0.suffix) != nil }.map { $0.url }
    }

    private static func unsureNotes(in directory: URL) throws -> [URL] {
        try everyNote(in: directory).filter { note in
            note.suffix.hasSuffix(unsure)
                && UUID(uuidString: String(note.suffix.dropLast(unsure.count))) != nil
        }.map { $0.url }
    }

    private static func everyNote(in directory: URL) throws -> [(suffix: String, url: URL)] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return names.sorted().filter { $0.hasPrefix(prefix) }.map {
            (String($0.dropFirst(prefix.count)), directory.appendingPathComponent($0))
        }
    }
}
