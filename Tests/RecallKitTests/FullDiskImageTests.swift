import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallStorage

private let megabyte = 1 << 20

private final class Today: @unchecked Sendable {
    static let shared = Today()
    private let lock = NSLock()
    private var kept: [String: Int] = [:]

    subscript(name: String) -> Int? {
        get { lock.withLock { kept[name] } }
        set { lock.withLock { kept[name] = newValue } }
    }
}

private struct Image: @unchecked Sendable {
    let folder: URL
    let keys = InMemoryKeyStore()
    let database: RecallDatabase
    let files: EncryptedFileStore
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init(in volume: URL) throws {
        folder = volume.appendingPathComponent("case-\(UUID().uuidString)")
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        files = try EncryptedFileStore(
            dataDirectory: folder,
            key: Data(repeating: 7, count: 32),
            playbackFolder: folder.appendingPathComponent("playback")
        )
    }

    var filler: String { folder.deletingLastPathComponent().appendingPathComponent("filler").path }

    func free() -> Int64 {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return -1 }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    func fill() {
        let file = open(filler, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard file >= 0 else { return }
        defer { close(file) }
        for size in [4 << 20, 64 << 10, 4_096, 512, 1] {
            let block = [UInt8](repeating: UInt8(size % 251), count: size)
            var failures = 0
            while failures < 3 {
                if write(file, block, size) <= 0 { failures += 1; _ = fsync(file) }
            }
        }
    }

    func save(_ days: Double, words: Int) throws {
        var text = ""
        for index in 0..<words { text += "word\((Int(days * 1_000) &* 31 &+ index &* 7) % 9_000) " }
        try database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(-days * 86_400),
                appName: "Notes",
                bundleID: "com.apple.Notes",
                windowTitle: "Page",
                text: text,
                source: .accessibility
            )
        )
    }

    func video(_ days: Double) throws -> String {
        let start = now.addingTimeInterval(-days * 86_400)
        let path = try files.write(
            Data(repeating: 3, count: megabyte),
            kind: .video,
            startedAt: start,
            fileExtension: "mp4"
        )
        _ = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(60),
                bytes: EncryptedFileStore.size(of: files.folder.url(for: path)),
                width: 2,
                height: 2
            ),
            frames: (0..<60).map {
                PendingFrame(
                    capturedAt: start.addingTimeInterval(Double($0)),
                    offsetMilliseconds: $0 * 1_000
                )
            }
        )
        return path
    }

    func there(_ paths: [String]) -> Int {
        paths.count {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RECALL_FULL_DISK_VOLUME"] != nil),
    .serialized,
    arguments: [0, 200, 2_000].flatMap { old in
        [false, true].flatMap { journal in [false, true].map { [old, journal ? 1 : 0, $0 ? 1 : 0] } }
    }
)
func aRealFullDisk(setup: [Int]) throws {
    let (oldText, usesJournal, isFixed) = (setup[0], setup[1] == 1, setup[2] == 1)
    let volume = URL(
        fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["RECALL_FULL_DISK_VOLUME"]
        )
    )
    let image = try Image(in: volume)
    defer {
        try? FileManager.default.removeItem(atPath: image.filler)
        try? FileManager.default.removeItem(at: image.folder)
    }
    try image.database.inTransaction {
        for index in 0..<oldText { try image.save(100 + Double(index) / 500, words: 200) }
        for index in 0..<500 { try image.save(1 + Double(index) / 500, words: 200) }
    }
    let old = try (0..<10).map { try image.video(20 + Double($0) / 10) }
    let kept = try (0..<10).map { try image.video(3 + Double($0) / 10) }
    let checkpoint = try image.database.database.prepare("PRAGMA wal_checkpoint(TRUNCATE)")
    _ = try checkpoint.step()
    try checkpoint.reset()
    if usesJournal { for index in 0..<40 { try image.save(0.1 + Double(index) / 1_000, words: 400) } }
    image.fill()
    image.fill()
    let mustFill = volume.lastPathComponent == "APFS" && oldText > 0
    let nearlyFull: Int64 = 10 << 20
    for _ in 0..<20 where mustFill && image.free() >= nearlyFull {
        Thread.sleep(forTimeInterval: 0.25)
        image.fill()
    }
    let before = image.free()
    let isFull = before < nearlyFull
    let saving = Result { try image.save(0.01, words: 2_000) }
    let job = RetentionJob(
        database: image.database,
        mediaFolder: MediaFolder(dataDirectory: image.folder),
        policy: RetentionPolicy(
            videoDays: 14,
            audioDays: 30,
            textDays: 90,
            budgetBytes: 5 << 20,
            deletesOldTextWhenFull: true
        )
    )
    let result = Result { try isFixed ? job.run(now: image.now) : job.clean(now: image.now) }
    let leftOld = image.there(old)
    let leftKept = image.there(kept)
    let after = image.free()
    let savingAfter = Result { try image.save(0.02, words: 2_000) }
    let reopened = Result { try RecallDatabase.open(in: image.folder, keyStore: image.keys) }
    func word<T>(_ result: Result<T, any Error>) -> String {
        switch result {
        case .success: "ok"
        case .failure(let error): "\(error)".prefix(90).description
        }
    }
    let pair = "\(volume.lastPathComponent) \(oldText) \(usesJournal)"
    let today = Today.shared[pair]
    print(
        "DISK \(volume.lastPathComponent) oldText=\(oldText) journal=\(usesJournal) version=\(isFixed ? "fix" : "main")",
        "free \(before)->\(after) saveBefore=\(word(saving)) cleanup=\(word(result))",
        "old \(leftOld)/10 kept \(leftKept)/10 saveAfter=\(word(savingAfter))",
        "openAfter=\(word(reopened))",
        "full=\(isFull)",
        "limit=\((try? result.get())?.budget == nil ? "waits" : "ran")",
        "madeRoom=\((try? result.get())?.madeRoom == true)",
        "limitAfter=\((try? result.get())?.budget?.after ?? -1)",
        "compared=\(isFixed ? today.map { "\($0)/10" } ?? "nothing to compare, the old way failed" : "-")"
    )
    if !isFixed {
        if case .success = result { Today.shared[pair] = leftKept }
        if mustFill, isFull {
            #expect(throws: (any Error).self) { try result.get() }
            #expect(leftOld == 10 && leftKept == 10)
        }
    } else {
        let report = try result.get()
        if mustFill { #expect(report.madeRoom) }
        if report.madeRoom {
            #expect(leftKept == 10 && report.budget == nil)
        } else {
            #expect(report.budget != nil && leftKept >= today ?? 1)
        }
        #expect(leftOld == 0)
        if report.madeRoom { #expect(after - before > 5_000_000) }
        #expect(throws: Never.self) { try savingAfter.get() }
        #expect(throws: Never.self) { try reopened.get() }
        let text = try image.database.moments.moments(
            from: .distantPast,
            to: image.now.addingTimeInterval(-90 * 86_400)
        )
        #expect(text.isEmpty)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RECALL_FULL_DISK_VOLUME"] != nil))
func aRealDiskThatFillsUpAgainBetweenTheTwoRuns() throws {
    let volume = URL(
        fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["RECALL_FULL_DISK_VOLUME"]
        )
    )
    let image = try Image(in: volume)
    defer {
        try? FileManager.default.removeItem(atPath: image.filler)
        try? FileManager.default.removeItem(at: image.folder)
    }
    try image.database.inTransaction {
        for index in 0..<200 { try image.save(100 + Double(index) / 500, words: 200) }
    }
    let old = try (0..<10).map { try image.video(20 + Double($0) / 10) }
    let kept = try (0..<10).map { try image.video(3 + Double($0) / 10) }
    let checkpoint = try image.database.database.prepare("PRAGMA wal_checkpoint(TRUNCATE)")
    _ = try checkpoint.step()
    try checkpoint.reset()
    image.fill()
    image.fill()
    var job = RetentionJob(
        database: image.database,
        mediaFolder: MediaFolder(dataDirectory: image.folder),
        policy: RetentionPolicy(videoDays: 14, audioDays: 30, textDays: 90)
    )
    job.beforeDeleting = { step in
        if step == .oldText, image.there(old) < 10 {
            image.fill()
            image.fill()
        }
    }
    let result = Result { try job.run(now: image.now) }
    let text = try image.database.moments.count()
    let rows = try image.database.mediaFilePaths()
    print(
        "DISK \(volume.lastPathComponent) filled again: \("\(result)".prefix(160)) text left \(text)/200",
        "old \(image.there(old))/10 kept \(image.there(kept))/10 rows \(rows.count)",
        "note \(image.database.hasPendingPurge)"
    )
    #expect(image.there(kept) == 10)
    #expect(Set(kept).isSubset(of: rows))
    if text < 200, case .failure = result { #expect(image.database.hasPendingPurge) }
}
