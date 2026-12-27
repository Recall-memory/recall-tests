import Foundation
import Testing

@testable import RecallStorage

private struct Folders {
    let root: URL
    let day: URL

    init() throws {
        root = try makeTemporaryFolder("delete-while-files-move")
        day = root.appendingPathComponent("audio/2026-12-01", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        for name in ["one.m4a.enc", "two.m4a.enc"] { try add(name) }
    }

    func add(_ name: String) throws {
        try Data("x".utf8).write(to: day.appendingPathComponent(name))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func list(relistings: Int = 5, after listing: @escaping (URL) throws -> Void) throws
        -> PendingMediaRows.DeletionFiles
    {
        try PendingMediaRows.deletionFiles(
            under: root,
            writtenSince: .distantPast,
            before: .distantFuture,
            relistings: relistings
        ) { url in
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            try listing(url)
            return names
        }
    }
}

@Test func aRecordingRenamedWhileADeleteListsItIsFoundUnderItsNewName() throws {
    let folders = try Folders()
    defer { folders.remove() }
    var isFirst = true

    let files = try folders.list { url in
        guard url.lastPathComponent == "2026-12-01", isFirst else { return }
        isFirst = false
        try FileManager.default.moveItem(
            at: folders.day.appendingPathComponent("one.m4a.enc"),
            to: folders.day.appendingPathComponent("moved.m4a.enc")
        )
    }

    let expected = ["audio/2026-12-01/moved.m4a.enc", "audio/2026-12-01/two.m4a.enc"]
    #expect(files.paths.sorted() == expected)
    #expect(files.recent == Set(expected))
}

@Test func aFolderRemovedWhileADeleteListsItIsLeftOut() throws {
    let folders = try Folders()
    defer { folders.remove() }
    let other = folders.root.appendingPathComponent("audio/2026-12-02", isDirectory: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

    let files = try folders.list { url in
        guard url.lastPathComponent == "audio" else { return }
        try? FileManager.default.removeItem(at: other)
    }

    #expect(files.paths.count == 2)
}

@Test func aDeleteWhoseFilesNeverStopMovingFailsAfterItsLimit() throws {
    let folders = try Folders()
    defer { folders.remove() }
    var listings = 0

    let error = #expect(throws: POSIXError.self) {
        try folders.list(relistings: 3) { url in
            guard url.lastPathComponent == "2026-12-01" else { return }
            let current = folders.day.appendingPathComponent("one-\(listings).m4a.enc")
            listings += 1
            if listings == 1 {
                try folders.add("one-0.m4a.enc")
                try FileManager.default.removeItem(
                    at: folders.day.appendingPathComponent("one.m4a.enc")
                )
            } else {
                try FileManager.default.moveItem(
                    at: folders.day.appendingPathComponent("one-\(listings - 2).m4a.enc"),
                    to: current
                )
            }
        }
    }

    #expect(error?.code == .ENOENT)
    #expect(listings == 4)
}

@Test func aMissingMediaFolderHasNothingToDelete() throws {
    let folders = try Folders()
    folders.remove()
    #expect(try folders.list { _ in }.paths.isEmpty)
}

@Test func aRecordingMovedIntoAFolderThatWasAlreadyListedIsFound() throws {
    let folders = try Folders()
    defer { folders.remove() }
    let other = folders.root.appendingPathComponent("audio/2026-12-02", isDirectory: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: other.appendingPathComponent("three.m4a.enc"))
    var seen: [String] = []

    let files = try folders.list { url in
        let name = url.lastPathComponent
        guard name.hasPrefix("2026"), seen.count < 2 else { return }
        seen.append(name)
        guard seen.count == 2 else { return }
        let from = url.appendingPathComponent(
            name == "2026-12-01" ? "one.m4a.enc" : "three.m4a.enc"
        )
        let to = url.deletingLastPathComponent().appendingPathComponent(seen[0])
        try FileManager.default.moveItem(at: from, to: to.appendingPathComponent("moved.m4a.enc"))
    }

    #expect(files.paths.count == 3)
    #expect(files.paths.contains { $0.hasSuffix("/moved.m4a.enc") })
}

@Test func aMediaFolderThatGoesAwayDuringTheListingIsAnErrorNotAnEmptyList() throws {
    let folders = try Folders()
    defer { folders.remove() }
    let error = #expect(throws: POSIXError.self) {
        try folders.list { url in
            guard url.lastPathComponent == "2026-12-01" else { return }
            try FileManager.default.removeItem(at: folders.root)
        }
    }
    #expect(error?.code == .ENOENT)
}

@Test func anErrorOtherThanAMissingFileIsNotTriedAgain() throws {
    let folders = try Folders()
    defer { folders.remove() }
    var listings = 0
    #expect(throws: POSIXError(.EACCES)) {
        try folders.list { _ in
            listings += 1
            throw POSIXError(.EACCES)
        }
    }
    #expect(listings == 1)
}
