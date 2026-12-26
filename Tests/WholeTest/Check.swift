import CryptoKit
import Foundation
import RecallCore

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

enum State: Equatable { case here, gone(String), unsure(String) }

struct Belief {
    var words: [State]
    var later: [State]
    var files: [State]
    var limitGone: Set<Int> = []
}

extension World {
    func believe(upTo last: Int) -> Belief {
        let items = plan.items
        var b = Belief(words: items.map { _ in .gone("not yet") }, later: items.map { _ in .gone("not yet") }, files: items.map { _ in .gone("not yet") })
        var byK: [Int: [Fact]] = [:]
        for f in ledger.facts { byK[f.k, default: []].append(f) }
        var fileOwner: [String: Int] = [:]
        for f in ledger.facts where f.what == "file" { fileOwner[f.rest[1]] = Int(f.rest[0])! }
        var backed: Belief?, unlisted = Set<Int>()
        for k in 0...max(0, last) {
            let facts = byK[k] ?? [], done = facts.contains { $0.what == "done" }
            guard done || facts.contains(where: { $0.what == "begin" }) else { continue }
            let t = plan.events[k].at
            func each(_ body: (Int) -> Void) { for i in items.indices { body(i) } }
            switch plan.events[k].act {
            case .save(let i):
                let seen = facts.last { $0.what == "settledsave" }
                func state(_ n: Int) -> State { done ? .here : seen.map { $0.rest[n] == "1" ? .here : .gone("save \(k) never finished") } ?? .unsure("save \(k) was cut off") }
                b.words[i] = items[i].kind == .video ? .gone("a video has no words") : state(0)
                if [.sound, .video].contains(items[i].kind) { b.files[i] = state(1) }
            case .grow(let i):
                guard case .here = b.words[i] else { break }
                if done { if facts.contains(where: { $0.what == "grew" }) { b.later[i] = .here } }
                else if let seen = facts.last(where: { $0.what == "settledgrow" }) { b.later[i] = seen.rest[0] == "1" ? .here : .gone("change \(k) never finished") }
                else { b.later[i] = .unsure("change \(k) was cut off") }
            case .delete(let from, let to):
                each { i in
                    var item = items[i]
                    if case .here = b.later[i] {} else if case .unsure = b.later[i] {} else { item.grown = nil }
                    guard item.overlaps(from, to ?? 9e15) else { return }
                    let s: State = done ? .gone("deleted in \(k)") : .unsure("delete \(k) was cut off")
                    if b.words[i] == .here || done { b.words[i] = s }
                    if b.later[i] == .here || done { b.later[i] = s }
                    if b.files[i] == .here || done { b.files[i] = s }
                }
            case .cleanup:
                let ran = facts.contains { $0.what == "looked" }, cleaned = facts.contains { $0.what == "cleaned" }
                guard ran else { break }
                let s = plan.settings(at: t), heard = t - Double(s.audioDays) * day
                let running = items.indices.filter { items[$0].kind == .sound && b.files[$0] == .here && items[$0].end > heard && items[$0].start < heard }.map { items[$0].start }.min() ?? heard
                func out(_ why: String) -> State { cleaned ? .gone("\(why) in \(k)") : .unsure("cleanup \(k) was cut off") }
                func set(_ list: inout [State], _ i: Int, _ to: State) { if cleaned || list[i] == .here { list[i] = to } }
                each { i in
                    let item = items[i]
                    if item.start < t - Double(s.textDays) * day { set(&b.words, i, out("past its date")); set(&b.later, i, out("past its date")) }
                    if item.kind == .video, item.end < t - Double(s.videoDays) * day { set(&b.files, i, out("past its date")) }
                    if item.kind == .sound, item.start < min(heard, running) { set(&b.files, i, out("past its date")) }
                }
                if s.limit != nil {
                    if cleaned {
                        for f in facts where f.what == "left" {
                            if let i = fileOwner[f.rest[0]], b.files[i] == .here { b.files[i] = .gone("storage limit in \(k)"); b.limitGone.insert(i) }
                        }
                    } else {
                        each { i in if b.files[i] == .here, items[i].end < t - day { b.files[i] = .unsure("cleanup \(k) was cut off") } }
                    }
                }
            case .backup:
                if done {
                    backed = b
                    unlisted = []
                    for f in ledger.facts where f.what == "late" && f.k < k && waitsForEntry(Int(f.rest[0])!, f.k, k) { unlisted.insert(Int(f.rest[0])!) }
                }
            case .sendDeletions: if done, let old = backed { backed = merge(old, deletionsFrom: b) }
            case .restore:
                if done, let old = backed {
                    let now = b
                    b = old
                    each { i in
                        if now.words[i] == .here, old.words[i] != .here { b.words[i] = .gone("came after the last backup before restore \(k)") }
                        if now.later[i] == .here, old.later[i] != .here { b.later[i] = .gone("came after the last backup before restore \(k)") }
                        if now.files[i] == .here, old.files[i] != .here { b.files[i] = .gone("came after the last backup before restore \(k)") }
                        if unlisted.contains(i) { b.files[i] = .gone("came after the last backup before restore \(k), it had no entry yet") }
                        if old.files[i] == .here, case .gone(let why) = now.files[i], !why.hasPrefix("deleted") { b.files[i] = .unsure("it went between the last backup and restore \(k)") }
                        if old.files[i] == .here, case .gone(let why) = now.files[i], why.hasPrefix("deleted") { b.files[i] = .unsure("deleted after the last backup, not sent before restore \(k)") }
                    }
                }
            default: break
            }
            for f in facts where f.what == "resolved" {
                let i = Int(f.rest[0])!
                if case .unsure = b.files[i] { b.files[i] = f.rest[1] == "1" ? .here : .gone("it went around the last restore") }
            }
        }
        for (i, state) in forced { b.files[i] = state }
        return b
    }

    private func merge(_ old: Belief, deletionsFrom now: Belief) -> Belief {
        var old = old
        for i in plan.items.indices {
            if case .gone(let why) = now.words[i], why.hasPrefix("deleted") { old.words[i] = now.words[i] }
            if case .gone(let why) = now.later[i], why.hasPrefix("deleted") { old.later[i] = now.later[i] }
            if case .gone(let why) = now.files[i], why.hasPrefix("deleted") { old.files[i] = now.files[i] }
        }
        return old
    }

    func column(_ sql: String) throws -> [String] {
        let s = try database.database.prepare(sql)
        var all: [String] = []
        while try s.step() { all.append(s.string(at: 0) ?? "") }
        return all
    }

    static func found(in text: Data) -> Set<String> {
        var out = Set<String>()
        text.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var i = 0
            let n = p.count
            while i + 10 <= n {
                if p[i] == 0x7A, p[i + 1] == 0x71, p[i + 9] == 0x78, p[i + 8] == 0x61 || p[i + 8] == 0x62 {
                    let w = p[i..<(i + 10)]
                    if w.dropFirst(2).prefix(6).allSatisfy({ $0 >= 0x62 && $0 <= 0x6D }) { out.insert(String(decoding: w, as: UTF8.self)); i += 10; continue }
                }
                i += 1
            }
        }
        return out
    }

    func waitsForEntry(_ i: Int, _ save: Int?, _ k: Int) -> Bool {
        guard let save, ledger.facts.contains(where: { $0.what == "late" && $0.k == save }) else { return false }
        return !ledger.facts.contains { $0.what == "cleaned" && $0.k > save && $0.k <= k && plan.events[$0.k].at > plan.events[save].at + 1800 }
    }

    func settle(_ e: Int) throws {
        func facts(_ what: String) -> [Fact] { ledger.facts.filter { $0.k == e && $0.what == what } }
        guard facts("done").isEmpty else { return }
        switch plan.events[e].act {
        case .save(let i) where facts("settledsave").isEmpty:
            let words = Self.found(in: Data(try column("SELECT text FROM text_blocks UNION ALL SELECT text FROM moments UNION ALL SELECT text FROM transcript_segments UNION ALL SELECT note FROM pins").joined(separator: "\n").utf8))
            var hasFile = false
            if let path = facts("file").last?.rest[1] {
                let isListed = try rowFiles().contains(path)
                let isKept = !isListed && (try? media.read(PendingMediaRows.sidecarPath(for: path))).map { (try? JSONDecoder().decode(MediaRow.self, from: $0)) != nil } == true
                    && FileManager.default.fileExists(atPath: data.appendingPathComponent(path).path)
                hasFile = isListed || isKept
                if isKept, facts("late").isEmpty { ledger.note("late", e, "\(i)") }
            }
            ledger.note("settledsave", e, words.contains(plan.items[i].word) ? "1" : "0", hasFile ? "1" : "0")
        case .grow(let i) where facts("settledgrow").isEmpty:
            let text = try database.moments.storedRow(id: moment(plan.items[i]).id)?.moment.text ?? ""
            ledger.note("settledgrow", e, text.contains(plan.items[i].laterWord) ? "1" : "0")
        default: return
        }
    }

    func isSettledBy(_ k: Int, since c: Int) -> Bool {
        ledger.facts.contains { $0.what == "cleaned" && $0.k > c && $0.k <= k && plan.events[$0.k].at > plan.events[c].at + 1800 }
    }

    func filesAtBack() -> Set<String> {
        let names = (try? String(contentsOf: root.appendingPathComponent("driveatback.txt"), encoding: .utf8)) ?? ""
        return Set(names.split(separator: "\n").compactMap { name in name.range(of: "media/").map { String(name[$0.lowerBound...]) } })
    }

    var wentBack: Int? { ledger.facts.contains { $0.what == "backupoff" } ? ledger.facts.last { $0.what == "jump" }?.k : nil }

    func takenOnPurpose(_ i: Int, _ k: Int) -> Bool {
        guard wentMeanwhile(i) else { return false }
        guard let back = wentBack else { return true }
        if case .gone(let why) = later!.files[i], why.hasPrefix("deleted") { return true }
        return !ledger.facts.contains { $0.what == "cleaned" && $0.k > back && $0.k <= k }
    }

    func wentMeanwhile(_ i: Int) -> Bool {
        if later == nil {
            let file = root.appendingPathComponent("late.txt"), mine = ledger
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            ledger = Ledger(file)
            later = believe(upTo: ledger.facts.last { $0.what == "begin" }!.k)
            ledger = mine
        }
        if ledger.facts.contains(where: { $0.what == "planted" && $0.rest[0] == "\(i)" }) { return true }
        guard let path = ledger.facts.last(where: { $0.what == "file" && $0.rest[0] == "\(i)" })?.rest[1] else { return false }
        let inTheCopy = Set(((try? String(contentsOf: root.appendingPathComponent("copyfiles.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        guard !inTheCopy.contains(path) else { return false }
        if case .gone(let why) = later!.files[i] { return why.hasPrefix("past its date") || why.hasPrefix("deleted") || why.hasPrefix("storage limit") }
        return false
    }

    func staysAfterRestore(_ i: Int, _ k: Int) -> Bool {
        let cuts = Set(ledger.facts.filter { ["cut", "full"].contains($0.what) }.map(\.k))
        guard case .gone(let why) = believe(upTo: k).files[i], let save = ledger.facts.last(where: { $0.what == "file" && $0.rest[0] == "\(i)" })?.k else { return false }
        if why.hasPrefix("deleted") || ProcessInfo.processInfo.environment["WHOLE_CUT_CLEANUP_IS_RED"] == nil && (why.hasPrefix("past its date") || why.hasPrefix("storage limit")) && !cuts.contains(save) { guard let step = Int(why.split(separator: " ").last!), cuts.contains(step) else { return false } }
        else { guard cuts.contains(save) else { return false } }
        guard let restore = ledger.facts.last(where: { $0.what == "mac" && $0.k < k })?.k, plan.items[i].end < plan.events[restore].at + 2 * day else { return false }
        guard let clean = ledger.facts.last(where: { $0.what == "cleaned" && $0.k <= k })?.k else { return true }
        let t = plan.events[clean].at, s = plan.settings(at: t)
        return plan.items[i].end > t - Double(plan.items[i].kind == .sound ? s.audioDays : s.videoDays) * day - 2 * day
    }

    func isWholeHere(_ path: String, _ item: Item) -> Bool {
        var info = stat()
        guard lstat(data.appendingPathComponent(path).path, &info) == 0 else { return false }
        let known = root.appendingPathComponent("openedhere/\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)-\(item.id)")
        if FileManager.default.fileExists(atPath: known.path) { return true }
        guard (try? media.read(path)) == item.data else { return false }
        try? FileManager.default.createDirectory(at: known.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: known.path, contents: nil)
        return true
    }

    func isWhole(_ copy: FakeGoogleDrive.Stored, _ item: Item) -> Bool {
        let known = root.appendingPathComponent("opened/\(copy.id)")
        if FileManager.default.fileExists(atPath: known.path) { return true }
        let away = root.appendingPathComponent("reading"), folder = MediaFolder(dataDirectory: away)
        guard let key = try? keys(mac).readKey(named: .media), let store = try? EncryptedFileStore(dataDirectory: away, key: key), let url = try? folder.url(for: "media/video/one.mp4.enc") else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? copy.data.write(to: url)) != nil, (try? store.read("media/video/one.mp4.enc")) == item.data else { return false }
        try? FileManager.default.createDirectory(at: known.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: known.path, contents: nil)
        return true
    }

    func check(upTo k: Int, thorough: Bool, freshRound: Bool = false) async throws -> [String] {
        let b = believe(upTo: k), items = plan.items
        var bad: [String] = []
        func say(_ i: Int, _ what: String) { bad.append("\(items[i].kind) \(i) \(items[i].word): \(what)") }
        let joined = try column("""
            SELECT m.text || char(10) || coalesce((SELECT group_concat(b.text, char(10)) FROM moment_blocks AS l JOIN text_blocks AS b ON b.id = l.block_id WHERE l.moment_rowid = m.rowid), '') FROM moments AS m
            """)
        let titles = try column("SELECT window_title FROM moments"), said = try column("SELECT text FROM transcript_segments"), pins = try column("SELECT note FROM pins")
        var rows: [String: Int] = [:]
        for text in titles + said + pins { for w in Self.found(in: Data(text.utf8)) { rows[w, default: 0] += 1 } }
        var bodies: [String: Int] = [:]
        for text in joined { for w in Self.found(in: Data(text.utf8)) { bodies[w, default: 0] += 1 } }
        var paths: [Int: String] = [:]
        for f in ledger.facts where f.what == "file" { paths[Int(f.rest[0])!] = f.rest[1] }
        let entries = try column("SELECT file FROM audio_segments UNION ALL SELECT file FROM video_segments")
        let known = Set(entries), disk = Set(MediaSweep.files(under: recordings.root).map { MediaFolder.folderName + "/" + $0 })
        let frames = Dictionary(grouping: try column("SELECT v.file FROM frames AS f JOIN video_segments AS v ON v.id = f.video_segment_id")) { $0 }.mapValues(\.count)
        if entries.count != known.count { bad.append("one recording is listed twice") }
        let cleans = Set(ledger.facts.filter { $0.what == "cleaned" }.map(\.k)), cuts = Set(ledger.facts.filter { ["cut", "full"].contains($0.what) }.map(\.k))
        var saveOf: [Int: Int] = [:]
        for f in ledger.facts where f.what == "file" { saveOf[Int(f.rest[0])!] = f.k }
        let lastRestore = ledger.facts.last { $0.what == "mac" }?.k ?? -1
        let stored = Dictionary(drive.files().compactMap { f in f.name.range(of: "media/").map { (String(f.name[$0.lowerBound...]), f) } }, uniquingKeysWith: { $0.made > $1.made ? $0 : $1 })
        let line = try? database.currentBackupLine()?.id
        let names = drive.names(), onDrive = names.compactMap(RecordingName.init)
        let copies = Set(names.compactMap { name in name.range(of: "media/").map { String(name[$0.lowerBound...]) } })
        let own = Set(onDrive.filter { $0.line == line }.map(\.file))
        let wentBack = wentBack, atBack = wentBack == nil ? [] : filesAtBack()
        let lastRound = ledger.facts.last { $0.what == "round" }
        let roundIsFresh = lastRound.map { r in (r.k == k || freshRound) && r.rest[2] == "0" } ?? false
        let isSettled = !(ledger.facts.last { $0.what == "mac" }.map { m in !ledger.facts.contains { $0.what == "settled" && $0.k > m.k } } ?? false)
        for i in items.indices {
            switch b.words[i] {
            case .here:
                if rows[items[i].word] != 1 { say(i, "its text is listed \(rows[items[i].word] ?? 0) times instead of once") }
                if items[i].kind == .page {
                    var want = moment(items[i]).text
                    if b.later[i] == .here { want = moment(items[i], grown: true).text }
                    let there = try? database.moments.storedRow(id: moment(items[i]).id)?.moment.text
                    if there != want { if case .unsure = b.later[i], there == moment(items[i], grown: true).text {} else { say(i, "the page's text isn't exactly the same") } }
                }
                if items[i].kind == .page, bodies[items[i].word] != 1 { say(i, "the page's own text is there \(bodies[items[i].word] ?? 0) times") }
            case .gone(let why): if rows[items[i].word] != nil || bodies[items[i].word] != nil { say(i, "text is back or still here, though \(why)") }
            case .unsure: break
            }
            switch b.later[i] {
            case .here: if bodies[items[i].laterWord] != 1 { say(i, "the later part of the page is missing") }
            case .gone(let why): if bodies[items[i].laterWord] != nil { say(i, "the later part is still here, though \(why)") }
            case .unsure: break
            }
            guard let path = paths[i] else {
                if b.files[i] == .here { say(i, "no file was ever noted") }
                continue
            }
            switch b.files[i] {
            case .here:
                if !known.contains(path) {
                    if waitsForEntry(i, saveOf[i], k), disk.contains(path), disk.contains(PendingMediaRows.sidecarPath(for: path)) { ledger.note("waiting", k, "\(i)") }
                    else { say(i, "the recording's entry is missing") }
                    break
                }
                if items[i].kind == .video, frames[path] != 5 { say(i, "it has \(frames[path] ?? 0) of 5 pictures") }
                if disk.contains(path) {
                    if !isWholeHere(path, items[i]) { say(i, "the recording doesn't open with the same content") }
                } else if (saveOf[i] ?? 0) > lastRestore { say(i, "the recording's file is missing") }
                else if !copies.contains(path), takenOnPurpose(i, k) { ledger.note("meanwhile", k, "\(i)") }
                else if !copies.contains(path) { say(i, "the recording is neither here nor on Drive") }
                if let copy = stored[path], !isWhole(copy, items[i]) { say(i, "its copy on Drive doesn't open with the same content") }
                if roundIsFresh, line != nil, !own.contains(path), isSettled {
                    if wentBack != nil, !copies.contains(path), !disk.contains(path), takenOnPurpose(i, k) { ledger.note("wasremoved", k, "\(i)") } else { say(i, "no copy on Drive after a finished round") }
                }
            case .gone(let why):
                if known.contains(path) { say(i, "the recording is still listed, though \(why)") }
                if disk.contains(path), !why.contains("came after") {
                    let mayWait = (why.hasPrefix("deleted") || why.contains("never finished")) && !known.contains(path) && [saveOf[i], why.hasPrefix("deleted") ? Int(why.split(separator: " ").last!) : nil].contains { c in
                        c.map { c in cuts.contains(c) && !isSettledBy(k, since: c) } ?? false
                    }
                    if mayWait {
                        ledger.note("leftover", k, "\(i)")
                        if cuts.contains(saveOf[i]!), copies.contains(path) { say(i, "a leftover of a cut save was sent to Drive") }
                    } else if !known.contains(path), staysAfterRestore(i, k) { ledger.note("restoredstay", k, "\(i)", why.hasPrefix("deleted") ? "delete" : why.contains("never finished") || cuts.contains(saveOf[i] ?? -1) ? "save" : "cleanup") } else { say(i, "the recording's file is still here, though \(why)") }
                }
                if copies.contains(path), why.contains("came after") { ledger.note("aftercopy", k, "\(i)") }
                if roundIsFresh, isSettled, copies.contains(path), !why.contains("came after") {
                    if atBack.contains(path), !own.contains(path) { ledger.note("older", k, "\(i)") } else { say(i, "still on Drive after a finished round, though \(why)") }
                }
            case .unsure(let why):
                guard why.contains("restore"), let restore = ledger.facts.last(where: { $0.what == "mac" })?.k, ledger.facts.contains(where: { $0.what == "cleaned" && $0.k > restore }), roundIsFresh || freshRound else { break }
                let opens = disk.contains(path) ? isWholeHere(path, items[i]) : stored[path].map { isWhole($0, items[i]) } ?? false
                if known.contains(path), opens { ledger.note("resolved", k, "\(i)", "1") }
                else if !known.contains(path), !disk.contains(path), !copies.contains(path) { ledger.note("resolved", k, "\(i)", "0") }
                else { ledger.note("odd", k, "\(i)", "entry-\(known.contains(path))-file-\(disk.contains(path))-copy-\(copies.contains(path))") }
            }
        }
        let listedPaths = Set(paths.values)
        let openCuts = cuts.filter { !isSettledBy(k, since: $0) }.count
        let partials = disk.filter { $0.hasSuffix(".partial") }
        if partials.count > openCuts { bad.append("\(partials.count) half-written files, but only \(openCuts) steps were cut since the last cleanup") }
        if !partials.isEmpty { ledger.note("partial", k, "\(partials.count)") }
        var sidecarOwner: [String: Int] = [:]
        for (i, path) in paths { sidecarOwner[PendingMediaRows.sidecarPath(for: path)] = i }
        for file in disk.subtracting(known).subtracting(partials).subtracting(listedPaths) {
            guard PendingMediaRows.isSidecar(String(file.dropFirst(MediaFolder.folderName.count + 1))), let i = sidecarOwner[file] else { bad.append("a file nobody knows: \(file)"); continue }
            let isWaiting = b.files[i] == .here && waitsForEntry(i, saveOf[i], k)
            let isOpen = [saveOf[i], { if case .gone(let why) = b.files[i], why.hasPrefix("deleted") { Int(why.split(separator: " ").last!) } else { nil } }()].contains { c in c.map { cuts.contains($0) && !isSettledBy(k, since: $0) } ?? false }
            if !isWaiting, !isOpen, !staysAfterRestore(i, k), !known.contains(paths[i]!) || isSettledBy(k, since: saveOf[i]!) { say(i, "a note beside the recording is left over") }
        }
        let deletedWords = Set(items.indices.filter { if case .gone(let why) = b.words[$0] { why.hasPrefix("deleted") } else { false } }.map { items[$0].word })
            .union(items.indices.filter { if case .gone(let why) = b.later[$0] { why.hasPrefix("deleted") } else { false } }.map { items[$0].laterWord })
        for name in try FileManager.default.contentsOfDirectory(atPath: data.path) where name.hasPrefix(RecallDatabase.fileName + ".") || name.hasPrefix(RecallDatabase.fileName + "-") {
            guard !name.hasSuffix("-wal"), !name.hasSuffix("-shm") else { continue }
            ledger.note("copy", k, name)
            guard let raw = try? RawPages(key: keys(mac).readKey(named: .database)!).plain(in: data.appendingPathComponent(name)) else { bad.append("a database copy can't be read: \(name)"); continue }
            let still = raw.reduce(into: Set<String>()) { $0.formUnion(Self.found(in: $1)) }.intersection(deletedWords)
            if !still.isEmpty { bad.append("the database copy \(name) still holds \(still.count) deleted texts, such as \(still.first!)") }
        }
        if try column("PRAGMA integrity_check") != ["ok"] { bad.append("the database fails SQLite's check") }
        if try !column("PRAGMA foreign_key_check").isEmpty { bad.append("broken links between entries") }
        for index in Schema.searchIndexes {
            do { try database.database.execute("INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)") } catch { bad.append("search index \(index) fails its check: \(error)") }
        }
        let gone = items.indices.filter { if case .gone(let w) = b.words[$0] { w != "not yet" && !w.contains("a video") } else { false } }
        let here = items.indices.filter { b.words[$0] == .here }
        var r = RNG(s: UInt64(k) + 5)
        for i in thorough ? here : Array(here.shuffled(using: &r).prefix(12)) + Array(here.suffix(3)) {
            let word = items[i].word
            let found = switch items[i].kind {
            case .page: (try? database.moments.search(word).count) ?? -1
            case .sound: (try? database.transcripts.search(word).count) ?? -1
            default: 1
            }
            if found != 1 { say(i, "search finds it \(found) times") }
        }
        if database.hasPendingPurge {
            ledger.note("pending", k)
            bad.append("deleted text is still waiting to be scrubbed, although the app tried again")
        } else {
            ledger.note("scrubbed", k)
            var terms = Set<String>()
            for index in Schema.searchIndexes {
                try database.database.execute("CREATE VIRTUAL TABLE temp.\(index)_seen USING fts5vocab(main, \(index), row)")
                terms.formUnion(try column("SELECT term FROM temp.\(index)_seen WHERE term LIKE 'zq%'"))
                try database.database.execute("DROP TABLE temp.\(index)_seen")
            }
            let file = data.appendingPathComponent(RecallDatabase.fileName), pages = RawPages(key: try keys(mac).readKey(named: .database)!)
            let raw = try pages.plain(in: file)
            let left = raw.reduce(into: Set<String>()) { $0.formUnion(Self.found(in: $1)) }
            for i in gone {
                if terms.contains(items[i].word) || terms.contains(items[i].laterWord) { say(i, "still in the search index") }
                let still = [items[i].word, items[i].laterWord].filter(left.contains)
                if !still.isEmpty, ProcessInfo.processInfo.environment["WHOLE_KNOWN_IS_RED"] == nil, still.allSatisfy({ rows[$0] == nil && bodies[$0] == nil && !terms.contains($0) }) {
                    let rests = try still.map { try knownRest($0, pages, file) }
                    if !rests.contains(nil) { ledger.note("known", k, "\(i)", rests.contains("journal") ? "journal" : "file"); continue }
                }
                if left.contains(items[i].word) || left.contains(items[i].laterWord), case .gone(let why) = b.words[i] {
                    if why.contains("never finished") { ledger.note("rawleft", k, "\(i)"); continue }
                    say(i, "still in the database's raw pages, though \(why)") }
            }
        }
        if let rounds = roundProblems(k) { bad.append(rounds) }
        func many(_ list: [State], _ what: String) -> Int { list.filter { if case .gone(let why) = $0 { why.hasPrefix(what) } else { false } }.count }
        let restored = lastRestore < 0 ? -1 : plan.events[lastRestore].at
        ledger.note("looks", k, "\(b.words.filter { $0 == .here }.count)", "\(many(b.words, "deleted"))", "\(many(b.words, "past its date"))", "\(b.files.filter { $0 == .here }.count)", "\(many(b.files, "deleted"))", "\(many(b.files, "past its date"))", "\(many(b.files, "storage limit"))",
            "\(items.indices.filter { b.words[$0] == .here && items[$0].end < restored }.count)", "\(items.indices.filter { b.files[$0] == .here && items[$0].end < restored }.count)")
        return bad
    }

    func roundProblems(_ k: Int) -> String? {
        let rounds = ledger.facts.filter { $0.what == "round" && $0.k <= k }
        if let last = rounds.last, last.rest[3] != "0" {
            let red = "round \(last.k) says \(last.rest[3]) recordings are missing"
            guard let back = wentBack, last.k > back else { return red }
            if last.k == k {
                let went = Set(ledger.facts.filter { ["wasremoved", "meanwhile"].contains($0.what) && $0.k == k }.map { $0.rest[0] }).count
                guard went == Int(last.rest[3])! else { return "\(red), but the newer history had removed \(went) of them" }
                ledger.note("explained", k, last.rest[3])
            } else if !ledger.facts.contains(where: { $0.what == "explained" && $0.k == last.k }) { return red }
        }
        guard let last = rounds.last, last.rest[2] != "0" else { return nil }
        let finished = rounds.last { $0.rest[2] == "0" }?.k ?? rounds[0].k
        return plan.events[last.k].at - plan.events[finished].at > 3 * day ? "no round has finished for three days" : nil
    }

    var isOverfull: Bool { ledger.facts.last { ["overfull", "madeup"].contains($0.what) }?.what == "overfull" }

    var isSmallOver: Bool { ledger.facts.last { ["smallover", "smallmade"].contains($0.what) }?.what == "smallover" }

    func limitProblems(_ k: Int) -> [String] {
        let facts = ledger.facts.filter { $0.k == k }
        let set = plan.settings(at: plan.events[k].at)
        guard let limit = set.fits ? 1_000_000_000 : set.limit, facts.contains(where: { $0.what == "cleaned" }), let before = facts.last(where: { $0.what == "before" }), let after = facts.last(where: { $0.what == "after" }), let size = facts.last(where: { $0.what == "size" }) else { return [] }
        let t = plan.events[k].at, b = believe(upTo: k), was = believe(upTo: k - 1)
        let restored = ledger.facts.last { $0.what == "mac" && $0.k < k }.map { plan.events[$0.k].at } ?? -1
        let went = plan.items.indices.filter { b.files[$0] == .gone("storage limit in \(k)") }
        let aged = plan.items.indices.filter { b.files[$0] != .here && was.files[$0] == .here && !went.contains($0) }
        let stayed = plan.items.indices.filter { b.files[$0] == .here && plan.items[$0].end < t - day - 1 && plan.items[$0].start > restored }
        var bad: [String] = []
        func pick(_ list: [Int], _ kind: Kind) -> [Item] { list.map { plan.items[$0] }.filter { $0.kind == kind } }
        for kind in [Kind.video, .sound] {
            if let newest = pick(went, kind).map(\.end).max(), let oldest = pick(stayed, kind).map(\.end).min(), newest > oldest { bad.append("the storage limit in \(k) took a newer \(kind) before an older one") }
        }
        if !pick(went, .sound).isEmpty, !pick(stayed, .video).isEmpty { bad.append("the storage limit in \(k) took sound while old video was left") }
        if went.contains(where: { plan.items[$0].end > t - day }) { bad.append("the storage limit in \(k) took something from the last 24 hours") }
        let gone = Dictionary(facts.filter { $0.what == "gone" }.map { ($0.rest[0], Int64($0.rest[1])!) }, uniquingKeysWith: { $1 })
        let paths = Dictionary(ledger.facts.filter { $0.what == "file" }.map { (Int($0.rest[0])!, $0.rest[1]) }, uniquingKeysWith: { $1 })
        let unlisted = facts.filter { $0.what == "unlisted" }.reduce(Int64(0)) { $0 + Int64($1.rest[0])! }
        func bytes(_ i: Int) -> Int64 { paths[i].flatMap { gone[$0] } ?? 0 }
        func bytes(_ list: [Int]) -> Int64 { list.reduce(0) { $0 + bytes($1) } }
        if let i = went.first(where: { bytes($0) == 0 }) { bad.append("the storage limit in \(k) took \(plan.items[i].word), a \(plan.items[i].kind) without a file on this Mac") }
        let media = Int64(before.rest[0])! - bytes(aged), text = max(Int64(before.rest[1])!, Int64(after.rest[1])!), less = min(Int64(before.rest[1])!, Int64(after.rest[1])!)
        if !went.isEmpty, media + unlisted + text <= limit { bad.append("the storage limit in \(k) took recordings although only \(media + text) bytes were used") }
        if let last = went.max(by: { (plan.items[$0].kind == .sound ? 1 : 0, plan.items[$0].end) < (plan.items[$1].kind == .sound ? 1 : 0, plan.items[$1].end) }), media - bytes(went) + bytes(last) + unlisted + text < limit { bad.append("the storage limit in \(k) took more than it needed: \(went.map { let i = plan.items[$0]; return "\(i.kind) \(i.bytes) day \((i.end / day * 100).rounded() / 100)" }.joined(separator: ", ")); by age \(aged.map { let i = plan.items[$0]; return "\(i.kind) \(i.bytes)" }.joined(separator: ", "))") }
        let own = restored < 0 ? Int64(after.rest[0])! : facts.last { $0.what == "own" }.map { Int64($0.rest[0])! } ?? 0
        if !set.fits, !stayed.isEmpty, size.rest[2] == "-", Int64(size.rest[0])! > limit { ledger.note("limited", k, restored < 0 ? "never" : "restored") }
        if !set.fits, own + less > limit, !stayed.isEmpty, size.rest[2] == "-" {
            let wasFull = facts.contains { $0.what == "filled" } && !facts.contains { $0.what == "full" }
            let mayWait = wasFull && !isOverfull && ProcessInfo.processInfo.environment["WHOLE_FULL_MAY_WAIT"] != nil
            let over = own + less - limit, empty = facts.last { $0.what == "empty" }.map { Int64($0.rest[0])! } ?? 0
            let byRecall = Int64(size.rest[1])! - limit
            let isSmall = !isSmallOver && byRecall > 0 && byRecall <= 32_768 && over <= empty + byRecall && over > empty && ProcessInfo.processInfo.environment["WHOLE_SMALL_IS_RED"] == nil
            if isSmall { ledger.note("smallover", k, "\(byRecall)") } else if over <= empty, isSmallOver { ledger.note("smallmade", k) }
            let mayBeEmpty = over <= empty && ProcessInfo.processInfo.environment["WHOLE_EMPTY_PAGES_ARE_RED"] == nil
            if over <= empty { ledger.note("emptyover", k, "\(over)") }
            if mayBeEmpty { if isOverfull { ledger.note("madeup", k) } } else if wasFull { ledger.note("overfull", k, "\(over)") }
            if !mayWait, !mayBeEmpty, !isSmall { bad.append("still \(over + limit) bytes after cleanup \(k)\(restored < 0 ? "" : " without what was restored"), over the limit, \(empty) of them empty pages in the database file\(wasFull ? ", on a disk that was full" : "")") }
        } else if own + less <= limit + (facts.last { $0.what == "empty" }.map { Int64($0.rest[0])! } ?? 0) {
            if isOverfull, own + less <= limit { ledger.note("madeup", k) }
            if isSmallOver { ledger.note("smallmade", k) }
        } else if isSmallOver { bad.append("cleanup \(k) didn't make up for the one before it, \(own + less - limit) bytes over the limit") }
        let isFirst = facts.contains { $0.what == "first" }
        if set.fits, isFirst {
            let took = Set(facts.filter { $0.what == "firsttook" }.map { $0.rest[0] })
            let now = went.filter { i in ledger.facts.contains { $0.what == "file" && $0.rest[0] == "\(i)" && took.contains($0.rest[1]) } }
            if !now.isEmpty { bad.append("the default limit in \(k) took \(now.count) recordings in the first cleanup after a start") }
            if !ledger.facts.contains(where: { $0.what == "fits" && $0.k == k }) { ledger.note("fits", k, "0", "0") }
        }
        if set.fits, !isFirst, let last = ledger.facts.last(where: { $0.what == "after" && $0.k < k }) {
            let used = media + Int64(before.rest[1])!, was = Int64(last.rest[0])! + Int64(last.rest[1])!
            let added = bytes(plan.items.indices.filter { i in ledger.facts.contains { $0.what == "file" && $0.rest[0] == "\(i)" && $0.k > last.k && $0.k < k } })
            let should = max(limit, used - max(0, min(used - was, added)))
            let now = Int64(after.rest[0])! + less
            var oldest: Item?
            for item in pick(stayed, .video) where item.end < (oldest?.end ?? .infinity) { oldest = item }
            let most: Int64 = should + Int64(oldest?.bytes ?? 0) + 1_000_000
            if restored < 0, now >= most, !stayed.isEmpty, size.rest[2] == "-" { bad.append("the default limit in \(k) freed too little: \(now) bytes, should be at most \(should)") }
            if !ledger.facts.contains(where: { $0.what == "fits" && $0.k == k }) {
                let counts = restored < 0 && !stayed.isEmpty && size.rest[2] == "-"
                ledger.note("fits", k, "\(counts ? max(0, used - should) : 0)", "\(counts ? max(0, used - now) : 0)")
            }
            let start = ledger.facts.last { $0.what == "first" && $0.k <= k }?.k ?? 0
            let sums = ledger.facts.filter { $0.what == "fits" && $0.k >= start }
            let behind = sums.reduce(Int64(0)) { max(0, $0 + Int64($1.rest[0])! - Int64($1.rest[1])!) }
            let biggest = Int64(plan.items.map(\.bytes).max() ?? 0)
            if behind >= biggest + 1_000_000 { bad.append("the default limit is \(behind) bytes behind by cleanup \(k)") }
        }
        return bad
    }
}

extension RawPages {
    func plain(in file: URL) throws -> [Data] {
        let journal = URL(fileURLWithPath: file.path + "-wal")
        return try (Self.pages(in: try Data(contentsOf: file)) + Self.frames(in: (try? Data(contentsOf: journal)) ?? Data())).map { try decrypt($0.data, number: $0.number) }
    }
}
