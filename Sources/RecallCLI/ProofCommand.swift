import ArgumentParser
import Foundation
import RecallCore
import RecallKeychain

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

private struct Known: Codable { var word: String; var at: Double; var isSound: Bool }
private struct List: Codable { var here: [Known]; var gone: [String] }
private struct ProofError: Error { var what: String; init(_ what: String) { self.what = what } }

private final class NewMacKeys: KeyStore, @unchecked Sendable {
    private var all: [String: Data] = [:]
    private let lock = NSLock()
    func readKey(named name: KeyName) throws -> Data? { lock.withLock { all[name.rawValue] } }
    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        lock.withLock {
            guard all[name.rawValue] == nil else { return false }
            all[name.rawValue] = key
            return true
        }
    }
}

struct ProofCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "proof")

    @OptionGroup var data: DataOptions
    @Option var rounds = 12
    @Option var seed = 1
    @Flag var look = false

    func run() throws {
        setlinebuf(stdout)
        let folder = data.directory, look = look, rounds = rounds, seed = seed
        guard folder.path.contains("recall-hunt-data"), KeychainKeyStore.defaultService.hasPrefix("crashtest.") else { throw ProofError("only with made-up data") }
        let red = try Blocking.run { try await look ? Proof.look(folder) : Proof(folder, seed: seed).run(rounds) }
        if red > 0 { print("PROOF RED \(red)"); throw ExitCode(3) }
        print(look ? "LOOK GREEN" : "PROOF GREEN")
    }
}

private final class Proof {
    let folder: URL, keys = KeychainKeyStore()
    var open: RecallDatabase
    var number: UInt64
    var made = 0, red = 0, wrongWords = 0
    var said: [String: Int] = [:], count: [String: Int] = [:]
    var list = List(here: [], gone: [])
    let drive = FakeGoogleDrive()
    var isOn = false
    let code: RecoveryCode

    init(_ folder: URL, seed: Int) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        open = try RecallDatabase.open(in: folder, keyStore: KeychainKeyStore())
        number = UInt64(seed) &* 1_000_003 &+ 7
        code = RecoveryCode()
    }

    func next(_ n: Int) -> Int {
        number = number &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((number >> 33) % UInt64(n))
    }

    func bad(_ what: String) { red += 1; print("RED \(what)") }
    func add(_ what: String, _ n: Int = 1) { count[what, default: 0] += n }

    static func column(_ d: RecallDatabase, _ sql: String) throws -> [String] {
        try d.database.locked {
            let s = try d.database.prepare(sql)
            var all: [String] = []
            while try s.step() { all.append(s.string(at: 0) ?? "") }
            return all
        }
    }

    static func words(_ d: RecallDatabase) -> String {
        do { return try column(d, "PRAGMA integrity_check").joined(separator: " | ") } catch { return "\(error)" }
    }

    static func indexes(_ d: RecallDatabase) -> [String] {
        Schema.searchIndexes.compactMap { index in
            do { try d.database.execute("INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)"); return nil } catch { return "\(index): \(error)" }
        }
    }

    static func disagree(_ d: RecallDatabase, _ list: List) throws -> [String] {
        var out: [String] = []
        let rows = try (column(d, "SELECT text FROM moment_texts") + column(d, "SELECT text FROM transcript_segments")).joined(separator: "\n")
        for k in list.here {
            if !rows.contains(k.word) { out.append("\(k.word) should be there and isn't") }
            let hits = try k.isSound ? d.transcripts.search(k.word).count : d.moments.search(k.word).count
            if hits != 1 { out.append("\(k.word) is there, but search finds it \(hits) times") }
        }
        for word in list.gone {
            if rows.contains(word) { out.append("\(word) was deleted and is still there") }
            if try !d.moments.search(word).isEmpty || !d.transcripts.search(word).isEmpty { out.append("\(word) was deleted and search still finds it") }
        }
        return out
    }

    func fresh() throws -> RecallDatabase {
        guard let d = try RecallDatabase.openExisting(in: folder, keyStore: keys) else { throw ProofError("no history") }
        return d
    }

    func fill(_ n: Int, sound: Bool? = nil) throws {
        let words = ["paper", "river", "window", "garden", "morning", "letter", "music", "corner", "winter", "station", "bridge", "quiet"]
        for _ in 0..<n {
            made += 1
            let word = "zwp" + String(format: "%06d", made), ago = next(4) == 0 ? Double(next(3_600)) : Double(next(3 * 86_400)), at = Date().addingTimeInterval(-ago - 5)
            let text = "\(word) " + (0..<(10 + next(60))).map { _ in words[next(words.count)] + (next(9) == 0 ? "\(next(9_999))" : "") }.joined(separator: " ")
            let isSound = sound ?? (made % 4 == 0)
            if isSound {
                try open.transcripts.insert(TranscriptRecord(audioSegmentID: nil, stream: .mic, startedAt: at, endedAt: at.addingTimeInterval(1), speaker: "Speaker 1", text: text))
            } else {
                try open.moments.insert(Moment(timestamp: at, appName: "Notes", bundleID: "com.example.notes", windowTitle: "page \(made)", url: nil, text: text, source: .accessibility))
            }
            list.here.append(Known(word: word, at: at.timeIntervalSince1970, isSound: isSound))
        }
    }

    func note(_ text: String) {
        guard text != "ok" else { add("the open connection said ok right after the delete"); return }
        wrongWords += 1
        said[text, default: 0] += 1
    }

    func backup(_ round: Int, went: Set<String>) async throws {
        let sees = Self.words(open)
        add(sees == "ok" ? "backups while the open connection said ok" : "backups while the open connection still saw the old index")
        let drive = drive
        var backup = FullBackup(database: open, dataDirectory: folder, keys: try RecoveryKeys(from: keys), connect: { drive.client })
        backup.sleep = { _ in }
        do {
            if isOn { _ = try await backup.run(now: Date()) } else { try await backup.turnOn(code: code, now: Date()); isOn = true; _ = try await backup.run(now: Date()) }
            add("backups right after a delete")
        } catch { bad("round \(round): the backup failed: \(error)"); return }
        let copy = FakeGoogleDrive()
        for f in drive.files() { copy.add(f.name, f.data) }
        let place = folder.deletingLastPathComponent().appendingPathComponent("restored-\(round)-recall-hunt-data/data")
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs = NewMacKeys()
        do {
            var restore = FullRestore(dataDirectory: place, keyStore: theirs, connect: { copy.client })
            restore.sleep = { _ in }
            _ = try await restore.run(code: code)
            guard let d = try RecallDatabase.openExisting(in: place, keyStore: theirs) else { throw ProofError("nothing was restored") }
            let words = Self.words(d), other = try Self.indexes(d) + Self.disagree(d, list)
            let rows = try (Self.column(d, "SELECT text FROM moment_texts") + Self.column(d, "SELECT text FROM transcript_segments")).joined(separator: "\n")
            let missing = Set((list.here.map(\.word) + went).filter { !rows.contains($0) })
            print("  restore \(round): \(missing.count) entries from before the delete are missing, \(went.count) were deleted, exactly the same ones: \(missing == went)")
            if missing != went { bad("round \(round): the restored history misses other entries than the deleted ones: \(missing.symmetricDifference(went).sorted().prefix(6))") }
            if words != "ok" || !other.isEmpty { bad("round \(round): the restored history: \(words), \(other.prefix(4))") } else { add("restores, whole and equal") }
        } catch { bad("round \(round): the restore failed: \(error)") }
        try? FileManager.default.removeItem(at: place.deletingLastPathComponent())
    }

    func run(_ rounds: Int) async throws -> Int {
        let choices = [("5m", 300.0), ("15m", 900.0), ("60m", 3_600.0), ("1d", 86_400.0)]
        for round in 1...rounds {
            try fill(round == 1 ? 900 : 150)
            _ = try open.moments.search(list.here.first { !$0.isSound }!.word)
            _ = try open.transcripts.search(list.here.first { $0.isSound }!.word)
            let before = Self.words(open)
            if before != "ok" { bad("round \(round): before the delete the open connection says \(before)") }
            let (last, long) = choices[next(4)], began = Date().timeIntervalSince1970
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            p.arguments = ["delete", "--data-dir", folder.path, "--last", last, "--yes"]
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            let ended = Date().timeIntervalSince1970
            guard p.terminationStatus == 0 else { bad("round \(round): recall delete ended with \(p.terminationStatus): \(out.suffix(300))"); continue }
            add("recall delete with the history open")
            let after = Self.words(open)
            note(after)
            let d = try fresh(), words = Self.words(d), indexes = Self.indexes(d)
            if words != "ok" { bad("round \(round): DAMAGED, a fresh connection says \(words)") } else { add("fresh connection says ok") }
            if !indexes.isEmpty { bad("round \(round): search index and rows disagree in a fresh connection: \(indexes)") }
            let rows = try (Self.column(d, "SELECT text FROM moment_texts") + Self.column(d, "SELECT text FROM transcript_segments")).joined(separator: "\n")
            var here: [Known] = []
            for k in list.here {
                let isGone = k.at > ended - long + 3, isSure = isGone || k.at < began - long - 3
                if isSure ? !isGone : rows.contains(k.word) { here.append(k) } else { list.gone.append(k.word) }
                if !isSure { add("too close to the limit to know") }
            }
            let went = Set(list.here.map(\.word)).subtracting(here.map(\.word))
            list.here = here
            for b in try Self.disagree(d, list).prefix(6) { bad("round \(round): \(b)") }
            add("kept entries looked up", list.here.count)
            add("deleted entries looked up", list.gone.count)
            if round % 3 == 0 { try await backup(round, went: went) }
            if round % 3 == 1 {
                try fill(2, sound: false)
                try fill(2, sound: true)
            } else {
                let probe = list.here.first { !$0.isSound }!.word, sound = list.here.first { $0.isSound }!.word
                if try open.moments.search(probe).count != 1 || open.transcripts.search(sound).count != 1 { bad("round \(round): the first search of the open connection after the delete is wrong") }
                if try !went.allSatisfy({ try open.moments.search($0).isEmpty && open.transcripts.search($0).isEmpty }) { bad("round \(round): the open connection still finds something deleted") }
            }
            let later = Self.words(open)
            if later != "ok" { bad("round \(round): after its next \(round % 3 == 1 ? "save" : "search") the open connection still says \(later)") } else { add("open connection says ok after its next \(round % 3 == 1 ? "save" : "search")") }
            for b in try Self.disagree(open, list).prefix(6) { bad("round \(round), open connection: \(b)") }
            if round % 3 == 2 { try await backup(round, went: went) }
            print("round \(round): deleted \(last), \(went.count) gone, \(list.here.count) kept. Open connection right after: \(after). Fresh: \(words). Open after its next use: \(later)")
        }
        try JSONEncoder().encode(list).write(to: folder.deletingLastPathComponent().appendingPathComponent("list.json"))
        try plants()
        for (text, n) in said.sorted(by: { $0.value > $1.value }) { print("SAID \(n) times: \(text)") }
        for (what, n) in count.sorted(by: { $0.key < $1.key }) { print("  \(n) \(what)") }
        print("  \(wrongWords) of \(rounds) times the open connection saw the old search index")
        return red
    }

    func plants() throws {
        for (n, what) in ["a part of the search index is wiped", "one kept entry is missing from the search index", "a page of the file is overwritten", "nothing"].enumerated() {
            let place = folder.deletingLastPathComponent().appendingPathComponent("plant-\(n)-recall-hunt-data")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            _ = try Self.column(open, "PRAGMA wal_checkpoint(TRUNCATE)")
            let file = place.appendingPathComponent(RecallDatabase.fileName)
            try FileManager.default.copyItem(at: folder.appendingPathComponent(RecallDatabase.fileName), to: file)
            var answer = ""
            do {
                if n < 2 {
                    let d = try RecallDatabase(databaseURL: file, keyStore: keys)
                    if n == 0 {
                        try d.database.execute("UPDATE moments_fts_data SET block = zeroblob(length(block)) WHERE id = (SELECT max(id) FROM moments_fts_data)")
                    } else {
                        try d.database.execute("INSERT INTO moments_fts(moments_fts, rowid, text, window_title, app_name, url) SELECT 'delete', moment_rowid, text, window_title, app_name, url FROM moment_texts ORDER BY moment_rowid LIMIT 1")
                    }
                    _ = try Self.column(d, "PRAGMA wal_checkpoint(TRUNCATE)")
                } else if n == 2 {
                    let h = try FileHandle(forWritingTo: file)
                    try h.seek(toOffset: 4_096 * 30)
                    try h.write(contentsOf: Data(repeating: 7, count: 4_096))
                    try h.close()
                }
                let d = try RecallDatabase(databaseURL: file, keyStore: keys)
                let words = Self.words(d)
                answer = ([words == "ok" ? "" : words] + Self.indexes(d)).filter { !$0.isEmpty }.joined(separator: " | ")
                if answer.isEmpty { answer = try Self.disagree(d, list).prefix(2).joined(separator: " | ") }
            } catch { answer = "\(error)" }
            if n == 3 ? !answer.isEmpty : answer.isEmpty { bad("planted: \(what), and the check says \(answer.isEmpty ? "nothing" : answer)") } else { print("planted: \(what): \(n == 3 ? "green, right" : "found, \(answer.prefix(160))")") }
        }
    }

    static func look(_ folder: URL) throws -> Int {
        guard let d = try RecallDatabase.openExisting(in: folder, keyStore: KeychainKeyStore()) else { throw ProofError("no history") }
        let list = try JSONDecoder().decode(List.self, from: Data(contentsOf: folder.deletingLastPathComponent().appendingPathComponent("list.json")))
        let words = words(d), other = try indexes(d) + disagree(d, list)
        print("after everything was closed, a new program says \(words), \(list.here.count) kept and \(list.gone.count) deleted entries looked up, \(other.count) wrong \(other.prefix(4))")
        return words == "ok" && other.isEmpty ? 0 : 1
    }
}
