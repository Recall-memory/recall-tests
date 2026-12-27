import Darwin
import Foundation
import RecallCore

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

final class FileKeys: KeyStore, @unchecked Sendable {
    let file: URL
    init(_ file: URL) { self.file = file }
    private func all() -> [String: Data] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Data].self, from: $0) } ?? [:]
    }
    func readKey(named name: KeyName) throws -> Data? { all()[name.rawValue] }
    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        var known = all()
        guard known[name.rawValue] == nil else { return false }
        known[name.rawValue] = key
        try JSONEncoder().encode(known).write(to: file, options: .atomic)
        return true
    }
}

enum Shim {
    private static func find(_ name: String) -> UnsafeMutableRawPointer {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { fatalError("shim missing") }
        return p
    }
    static let root = unsafeBitCast(find("whole_root"), to: (@convention(c) (UnsafePointer<CChar>) -> Void).self)
    static let shift = unsafeBitCast(find("whole_shift"), to: (@convention(c) (Double, Double) -> Void).self)
    static let arm = unsafeBitCast(find("whole_arm"), to: (@convention(c) (Int, Int, Int, Int) -> Void).self)
    static let grown = unsafeBitCast(find("whole_grown"), to: (@convention(c) () -> Int).self)
    static let seen = unsafeBitCast(find("whole_seen"), to: (@convention(c) () -> Int).self)
}

struct Fact { var k: Int; var what: String; var rest: [String] }

struct Ledger {
    let file: URL
    var facts: [Fact] = []
    init(_ file: URL) {
        self.file = file
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        facts = text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            return parts.count >= 2 ? Fact(k: Int(parts[1])!, what: parts[0], rest: Array(parts.dropFirst(2))) : nil
        }
    }
    mutating func note(_ what: String, _ k: Int, _ rest: String...) {
        let line = ([what, "\(k)"] + rest).joined(separator: " ") + "\n"
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        precondition(fd >= 0)
        let data = Data(line.utf8)
        precondition(data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count)
        close(fd)
        facts.append(Fact(k: k, what: what, rest: line.dropLast().split(separator: " ", omittingEmptySubsequences: false).dropFirst(2).map(String.init)))
    }
}

struct Info: Codable { var seed: Int; var days: Int; var zero: Double; var code: String }

final class World {
    let root: URL
    let info: Info
    let plan: Plan
    var ledger: Ledger
    let drive: FakeGoogleDrive
    var hasCleaned = false
    let code: RecoveryCode
    var mac = 0
    var database: RecallDatabase!
    var media: EncryptedFileStore!
    var dates: CleanupDates!
    var launched = (date: 0.0, steady: ContinuousClock.now)
    var clock = 0.0
    var later: Belief?
    var forced: [Int: State] = [:]

    init(_ root: URL) throws {
        precondition(root.path.contains("recall-hunt-data"))
        self.root = root
        info = try JSONDecoder().decode(Info.self, from: Data(contentsOf: root.appendingPathComponent("world.json")))
        plan = Plan(seed: info.seed, days: info.days)
        ledger = Ledger(root.appendingPathComponent("list.txt"))
        drive = FakeGoogleDrive(home: root.appendingPathComponent("drive"))
        code = try RecoveryCode(typed: info.code)
        mac = Int(ledger.facts.last { $0.what == "mac" }?.rest[0] ?? "0")!
    }

    static func make(_ root: URL, seed: Int, days: Int) throws {
        precondition(root.path.contains("recall-hunt-data"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let info = Info(seed: seed, days: days, zero: Date().timeIntervalSince1970 - Double(days + 12) * day, code: RecoveryCode().text)
        try JSONEncoder().encode(info).write(to: root.appendingPathComponent("world.json"))
    }

    static let disk = ProcessInfo.processInfo.environment["WHOLE_DISK"].map { URL(fileURLWithPath: $0) }
    func home(_ mac: Int) -> URL { (Self.disk?.appendingPathComponent("w\(info.seed)-recall-hunt-data") ?? root).appendingPathComponent("mac-\(mac)", isDirectory: true) }
    func folder(_ mac: Int) -> URL { home(mac).appendingPathComponent("data", isDirectory: true) }

    func fill(leaving free: Int) {
        let file = Self.disk!.appendingPathComponent("filler").path
        let fd = open(file, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        precondition(fd >= 0)
        var size = 1 << 20, at: off_t = 0
        let block = [UInt8](repeating: 9, count: size)
        while size >= 4096 {
            let n = pwrite(fd, block, size, at)
            if n > 0 { at += off_t(n) } else { precondition(errno == ENOSPC); size /= 2 }
        }
        ftruncate(fd, max(0, at - off_t(free)))
        fsync(fd)
        close(fd)
    }

    func empty() { unlink(Self.disk!.appendingPathComponent("filler").path) }
    var data: URL { folder(mac) }
    func keys(_ mac: Int) -> FileKeys { FileKeys(root.appendingPathComponent("keys-\(mac).json")) }
    var recordings: MediaFolder { MediaFolder(dataDirectory: data) }
    func date(_ t: Double) -> Date { Date(timeIntervalSince1970: info.zero + t) }
    var steady: ContinuousClock.Instant { launched.steady + .seconds(clock - launched.date) }

    func set(_ t: Double) {
        clock = t
        var now = timeval()
        Shim.shift(0, 0)
        gettimeofday(&now, nil)
        Shim.shift(info.zero + t - Double(now.tv_sec) - Double(now.tv_usec) / 1e6, 0)
    }

    func dateFiles(only: String? = nil) {
        let limit = info.zero + clock + 30
        for n in 0...(mac + 1) {
            let base = home(n)
            for path in only.map({ ["data/" + $0, "data/" + PendingMediaRows.sidecarPath(for: $0)] }) ?? FileManager.default.enumerator(atPath: base.path)?.compactMap({ $0 as? String }) ?? [] {
                let file = base.appendingPathComponent(path).path
                var info = stat()
                guard lstat(file, &info) == 0 else { continue }
                var t = timespec(tv_sec: Int(self.info.zero + clock), tv_nsec: 0)
                if path == "data/" + RecallDatabase.fileName, Double(info.st_birthtimespec.tv_sec) > limit { fatalError("the database was born in the future") }
                if Double(info.st_mtimespec.tv_sec) > limit {
                    var both = [t, t]
                    utimensat(AT_FDCWD, file, &both, AT_SYMLINK_NOFOLLOW)
                }
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                var want = attrlist()
                want.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
                want.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
                var answer = [UInt8](repeating: 0, count: 4 + MemoryLayout<timespec>.size)
                guard getattrlist(file, &want, &answer, answer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { continue }
                let added = answer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: timespec.self) }
                if Double(added.tv_sec) > limit { setattrlist(file, &want, &t, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) }
            }
        }
    }

    func start(at t: Double, trouble: Trouble = .none) throws {
        set(t)
        dateFiles()
        arm(trouble)
        defer { arm(.none) }
        database = try RecallDatabase.open(in: data, keyStore: keys(mac))
        media = try EncryptedFileStore.open(in: data, keyStore: keys(mac))
        dates = CleanupDates(dataDirectory: data)
        launched = (t, .now)
        dates.launched(now: Date(), steady: steady)
        if database.hasPendingPurge { _ = try database.purgeDeletedContent() }
    }

    func backup() throws -> FullBackup {
        let drive = drive
        var backup = FullBackup(database: database, dataDirectory: data, keys: try RecoveryKeys(from: keys(mac)), connect: { drive.client })
        backup.sleep = { _ in }
        return backup
    }

    func save(_ item: Item, _ k: Int) throws {
        let at = date(item.start), end = date(item.end)
        switch item.kind {
        case .page:
            try database.moments.insert(moment(item))
        case .pin:
            try database.pins.insert(Pin(time: at, app: "Notes", title: "pin \(item.id)", note: "\(item.word) pinned"))
        case .sound, .video:
            let file = try media.write(item.data, kind: item.kind == .sound ? .audio : .video, startedAt: at, fileExtension: item.kind == .sound ? "m4a" : "mp4")
            ledger.note("file", k, "\(item.id)", file)
            let bytes = try EncryptedFileStore.size(of: media.folder.url(for: file))
            let row: MediaRow = item.kind == .sound
                ? .audio(AudioSegment(stream: item.id % 3 == 0 ? .system : .mic, file: file, startedAt: at, endedAt: end, bytes: bytes))
                : .video(VideoSegment(displayID: 1, file: file, startedAt: at, endedAt: end, bytes: bytes, width: 2, height: 2),
                    frames: (0..<5).map { PendingFrame(capturedAt: at + Double($0) * 60, offsetMilliseconds: $0 * 60_000) })
            var id: Int64?
            do {
                if case .audio(let s) = try database.insert(row) { id = s.id }
            } catch {
                guard PendingMediaRows.keepOrRecordLoss(row, in: media) else { throw error }
                ledger.note("late", k, "\(item.id)")
                if item.kind == .video { return }
            }
            if item.kind == .sound {
                try database.transcripts.insert(TranscriptRecord(audioSegmentID: id, stream: item.id % 3 == 0 ? .system : .mic, startedAt: at, endedAt: end, speaker: "Speaker 1", text: "\(item.word) was said aloud"))
            }
        }
    }

    func moment(_ item: Item, grown: Bool = false) -> Moment {
        var r = RNG(s: UInt64(item.id) + 99)
        let id = UUID(uuid: (0..<16).map { _ in UInt8.random(in: 0...255, using: &r) }.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
        var m = Moment(id: id, timestamp: date(item.start), appName: "Notes", bundleID: "com.example.notes", windowTitle: "\(item.word) title",
            url: item.id % 3 == 0 ? "https://example.test/\(item.word)" : nil, text: "\(item.word) was on the screen\nfiller line \(item.id % 7) that repeats", source: .accessibility)
        if grown { m.text += "\n\(item.laterWord) came later"; m.updatedAt = date(item.grown!) }
        return m
    }

    var policy: RetentionPolicy {
        let now = plan.settings(at: clock)
        return RetentionPolicy(videoDays: now.videoDays, audioDays: now.audioDays, textDays: now.textDays, budgetBytes: now.limit.map { $0 + (ProcessInfo.processInfo.environment["WHOLE_OVER"].map { ["job": 100_000, "small": 20_000][$0] ?? 0 } ?? 0) }, fitsFreeSpace: now.fits)
    }

    var lastMark: CleanupMark? {
        let env = ProcessInfo.processInfo.environment
        guard hasCleaned || env["WHOLE_REMEMBER_MARK"] != nil else { return nil }
        return ledger.facts.last { $0.what == "size" }.map { CleanupMark(at: date(Double($0.rest[4])!), used: Int64($0.rest[env["WHOLE_FORGET_REST"] == nil ? 5 : 1])!, leftOver: Int64($0.rest[3])!) }
    }

    func cleanUp(_ k: Int) throws {
        let job = RetentionJob(database: database, mediaFolder: recordings, policy: policy, mediaFiles: LazyMediaFiles { [media] in media! }, lastCleanup: lastMark, freeSpace: { _ in 800_000_000 })
        var jump = try job.dateJump(by: dates, now: Date(), steady: steady)
        for n in 1...4 where jump != nil && jump?.asks == false {
            jump = try job.dateJump(by: dates, now: Date().addingTimeInterval(Double(n) * 240), steady: steady + .seconds(n * 240))
        }
        if let jump {
            guard jump.asks, dates.confirm(jump, now: Date(), steady: steady) else { ledger.note("wait", k, jump.line.replacingOccurrences(of: " ", with: "_")); return }
        }
        if let how = ProcessInfo.processInfo.environment["WHOLE_OVER"] {
            try database.database.execute("DROP TABLE IF EXISTS planted_empty; CREATE TABLE planted_empty (b BLOB); INSERT INTO planted_empty VALUES (zeroblob(\(how == "empty" ? 100_000 : 20_000))); DROP TABLE planted_empty")
        }
        let before = root.appendingPathComponent("before.txt")
        if !ledger.facts.contains(where: { $0.k == k && $0.what == "looked" }) {
            try rowFiles().sorted().joined(separator: "\n").write(to: before, atomically: true, encoding: .utf8)
            try localSizes().map { "\($0.key)\t\($0.value)" }.sorted().joined(separator: "\n").write(to: root.appendingPathComponent("before-sizes.txt"), atomically: true, encoding: .utf8)
            let sizes = try measure()
            ledger.note("before", k, "\(sizes.media)", "\(sizes.text)")
            ledger.note("looked", k)
        }
        let atStart = hasCleaned || !plan.settings.fits ? [] : try rowFiles()
        if !hasCleaned { ledger.note("first", k) }
        let report = try job.run(now: Date())
        guard report.fileErrors.isEmpty, report.budget?.errors.isEmpty != false else { throw Odd("cleanup: \(report.fileErrors) \(report.budget?.errors ?? [])") }
        let after = try measure()
        ledger.note("after", k, "\(after.media)", "\(after.text)")
        ledger.note("cleaned", k, "\(clock)")
        let empty = Int64(try column("PRAGMA freelist_count").first ?? "")!, page = Int64(try column("PRAGMA page_size").first ?? "")!
        ledger.note("empty", k, "\(empty * page)")
        let restored = ledger.facts.last { $0.what == "mac" && $0.k < k }.map { plan.events[$0.k].at } ?? -1
        let listed = try rowFiles(), mine = Set(ledger.facts.filter { $0.what == "file" && plan.items[Int($0.rest[0])!].start > restored }.map { $0.rest[1] })
        ledger.note("own", k, "\(listed.intersection(mine).reduce(Int64(0)) { $0 + (((try? FileManager.default.attributesOfItem(atPath: data.appendingPathComponent($1).path))?[.size] as? NSNumber)?.int64Value ?? 0) })")
        hasCleaned = true
        if let budget = report.budget { ledger.note("size", k, "\(budget.before)", "\(budget.after)", budget.shortfall == nil ? "-" : "short", "\(budget.leftOver)", "\(clock)", "\(min(budget.after, budget.budget))") }
        for (who, video, audio) in [("age", report.videoSegments, report.audioSegments), ("limit", report.budget?.videoSegments ?? [], report.budget?.audioSegments ?? [])] where !video.isEmpty || !audio.isEmpty {
            ledger.note("took", k, who, "video:" + video.map { "\($0.bytes)" }.joined(separator: ","), "sound:" + audio.map { "\($0.bytes)" }.joined(separator: ","))
        }
        let files = try rowFiles(), local = try localSizes()
        for (path, bytes) in local where !files.contains(path) { ledger.note("unlisted", k, "\(bytes)", (path as NSString).pathExtension) }
        for line in try String(contentsOf: root.appendingPathComponent("before-sizes.txt"), encoding: .utf8).split(separator: "\n") {
            let parts = line.split(separator: "\t").map(String.init)
            if local[parts[0]] == nil { ledger.note("gone", k, parts[0], parts[1]) }
        }
        guard plan.settings.limit != nil else { return }
        if !atStart.isEmpty { for file in atStart.subtracting(try rowFiles()) { ledger.note("firsttook", k, file) } }
        let was = Set(try String(contentsOf: before, encoding: .utf8).split(separator: "\n").map(String.init)), now = try rowFiles()
        for file in was.subtracting(now) { ledger.note("left", k, file) }
    }

    func loseCopy(_ k: Int) throws {
        guard let line = try database.currentBackupLine()?.id else { return }
        let listed = try rowFiles(), older = filesAtBack(), b = believe(upTo: k)
        let new = Set(drive.names().compactMap(RecordingName.init).filter { $0.line == line }.map(\.file))
        for f in ledger.facts where f.what == "file" {
            let i = Int(f.rest[0])!, file = f.rest[1]
            guard b.files[i] == .here, listed.contains(file), older.contains(file), new.contains(file), !FileManager.default.fileExists(atPath: data.appendingPathComponent(file).path) else { continue }
            drive.drop { RecordingName($0.name).map { $0.line == line && $0.file == file } ?? false }
            ledger.note("planted", k, "\(i)")
            return
        }
    }

    func scrubLater(_ k: Int, _ trouble: Trouble, _ grown: Int) throws {
        let env = ProcessInfo.processInfo.environment
        if env["WHOLE_KEEP_NOTE"] != nil, case .cleanup = plan.events[k].act { try database.markPurgePending() }
        guard database.hasPendingPurge else { return }
        let journal = (try? FileManager.default.attributesOfItem(atPath: data.appendingPathComponent(RecallDatabase.fileName + "-wal").path))?[.size] as? NSNumber
        ledger.note("owes", k, "\(trouble)".replacingOccurrences(of: " ", with: ""), "\(grown)", "\(journal ?? 0)")
        if env["WHOLE_DROP_NOTE"] != nil { try FileManager.default.removeItem(at: data.appendingPathComponent(RecallDatabase.fileName + "-purge-pending")) }
        else if env["WHOLE_KEEP_NOTE"] == nil {
            try database.finishPendingPurge()
            if database.hasPendingPurge { ledger.note("owesmore", k); try database.finishPendingPurge(now: ProcessInfo.processInfo.systemUptime + 120) }
        }
        ledger.note(database.hasPendingPurge ? "owesstill" : "paid", k)
    }

    func measure() throws -> (media: Int64, text: Int64) {
        func size(_ path: String) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: data.appendingPathComponent(path).path))?[.size] as? NSNumber)?.int64Value ?? 0 }
        let listed = try column("SELECT file FROM audio_segments UNION ALL SELECT file FROM video_segments")
        return (listed.reduce(0) { $0 + size($1) }, size(RecallDatabase.fileName) + size(RecallDatabase.fileName + "-wal"))
    }

    func localSizes() throws -> [String: Int64] {
        Dictionary(MediaSweep.files(under: recordings.root).map { (MediaFolder.folderName + "/" + $0, ((try? FileManager.default.attributesOfItem(atPath: recordings.root.appendingPathComponent($0).path))?[.size] as? NSNumber)?.int64Value ?? 0) }, uniquingKeysWith: { $1 })
    }

    func rowFiles() throws -> Set<String> { try database.mediaFilePaths() }

    func run(_ k: Int) async throws {
        let event = plan.events[k]
        if let off = ledger.facts.last(where: { $0.what == "backupoff" }), try FullBackupState.load(in: data) == nil {
            switch event.act {
            case .backup where off.rest[0] == "again":
                try await backup().turnOn(code: code, now: Date())
                ledger.note("onagain", k)
            case .backup, .round, .sendDeletions, .settle, .turnOff: return
            default: break
            }
        }
        switch event.act {
        case .save(let id): try save(plan.items[id], k)
        case .grow(let id):
            let item = plan.items[id]
            guard try database.moments.rowID(for: moment(item).id) != nil else { return }
            if try database.moments.update(moment(item, grown: true), replacing: nil) { ledger.note("grew", k, "\(id)") }
        case .restart, .end: break
        case .delete(let from, let to):
            let report = try RecentDeleter(database: database, mediaFolder: recordings, mediaFiles: LazyMediaFiles { [media] in media! })
                .delete(from: date(from), to: to.map(date) ?? .distantFuture)
            guard report.fileErrors.isEmpty, report.records.backupErrors.isEmpty else { throw Odd("delete: \(report.errorDetails)") }
            ledger.note("deleted", k, "\(from)", "\(to ?? 9e15)", report.records.purged ? "scrubbed" : "unscrubbed")
        case .cleanup: try cleanUp(k)
        case .turnOn: try await backup().turnOn(code: code, now: Date())
        case .turnOff:
            if let player = try backup().player() {
                for file in try rowFiles() where !FileManager.default.fileExists(atPath: data.appendingPathComponent(file).path) { _ = try await player.restore(file) }
            }
            _ = try await backup().turnOff(evenIfNotFound: true)
            ledger.note("off", k)
        case .backup:
            if database.hasPendingPurge { _ = try database.purgeDeletedContent() }
            _ = try await backup().run(now: Date()); ledger.note("backed", k)
        case .round:
            let report = try await backup().copyRecordings(finishedBefore: Date())
            if let problem = report.problem { throw Odd("round: \(problem)") }
            ledger.note("round", k, "\(report.uploaded)", "\(report.removed)", "\(report.count.waiting)", "\(report.count.missing)")
            if ProcessInfo.processInfo.environment["WHOLE_LOSE_COPY"] != nil, wentBack != nil, !ledger.facts.contains(where: { $0.what == "planted" }) { try loseCopy(k) }
        case .sendDeletions: try await backup().sendDeletions(); ledger.note("sent", k)
        case .restore:
            let next = mac + 1, drive = drive
            try FileManager.default.createDirectory(at: folder(next).deletingLastPathComponent(), withIntermediateDirectories: true)
            var restore = FullRestore(dataDirectory: folder(next), keyStore: keys(next), connect: { drive.client })
            restore.sleep = { _ in }
            do { _ = try await restore.run(code: code) } catch {
                guard ledger.facts.contains(where: { $0.what == "cut" && $0.k == k }), "\(error)".hasPrefix("This Mac already has Recall history") else { throw error }
                ledger.note("wasthere", k)
            }
        case .settle:
            do { try await backup().removeOldMacsBackup() } catch FullBackupError.oldMacHoldsMore(let extras) {
                ledger.note("extras", k, "\(extras.recordings.count)")
                try await backup().removeOldMacsBackup(agreedTo: extras)
            }
            ledger.note("settled", k)
        }
    }
}

struct Odd: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }
