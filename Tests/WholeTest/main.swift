import Darwin
import CryptoKit
import Foundation
import RecallCore

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

setlinebuf(stdout)
let args = CommandLine.arguments
func option(_ name: String) -> String? { args.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) } }
let root = URL(fileURLWithPath: args[2])

func child(_ program: String, _ arguments: [String]) throws -> (code: Int32, killed: Bool, out: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: program)
    p.arguments = arguments
    let shim = URL(fileURLWithPath: program).deletingLastPathComponent().appendingPathComponent("shim.dylib").path
    p.environment = ProcessInfo.processInfo.environment.merging(["DYLD_INSERT_LIBRARIES": shim]) { $1 }
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, p.terminationReason == .uncaughtSignal, out)
}

func arm(_ t: Trouble) {
    switch t {
    case .none: Shim.arm(0, 0, 0, 0)
    case .kill(let n, let torn): Shim.arm(n, 0, 0, torn ? 1 : 0)
    case .full(let n, let many): Shim.arm(0, n, many, 0)
    }
}

func halves(_ w: World, _ k: Int) throws -> [String] {
    guard case .delete(let from, let to) = w.plan.events[k].act else { return [] }
    let b = w.believe(upTo: k - 1), rows = try w.rowFiles()
    var paths: [Int: String] = [:]
    for f in w.ledger.facts where f.what == "file" { paths[Int(f.rest[0])!] = f.rest[1] }
    let words = World.found(in: Data(try w.column("SELECT window_title FROM moments UNION ALL SELECT text FROM transcript_segments UNION ALL SELECT note FROM pins").joined(separator: "\n").utf8))
    var there: [Bool] = []
    for item in w.plan.items {
        var item = item
        if b.later[item.id] != .here { item.grown = nil }
        guard item.overlaps(from, to ?? 9e15) else { continue }
        if b.words[item.id] == .here { there.append(words.contains(item.word)) }
        if b.files[item.id] == .here, let p = paths[item.id] { there.append(rows.contains(p)) }
    }
    return Set(there).count > 1 ? ["half of delete \(k) is done: \(there.filter { $0 }.count) of \(there.count) still there"] : []
}

func act(_ first: Int, until: Double) async throws -> Int32 {
    let w = try World(root)
    Shim.root("/" + root.lastPathComponent + "/mac-")
    func red(_ k: Int, _ bad: [String]) -> Int32 {
        for b in bad.prefix(12) { print("RED \(k) \(w.plan.events[k].act.name) day \(Int(w.plan.events[k].at / day)): \(b)") }
        if bad.count > 12 { print("RED and \(bad.count - 12) more") }
        return 3
    }
    var k = first, isRetry = false
    let begun = Set(w.ledger.facts.filter { $0.what == "begin" }.map(\.k)), done = Set(w.ledger.facts.filter { $0.what == "done" }.map(\.k))
    var opening = Trouble.none
    if k > 0, !begun.contains(k), case .restart = w.plan.events[k - 1].act, !args.contains("one"), !w.ledger.facts.contains(where: { $0.what == "opening" && $0.k == k }) {
        opening = w.plan.events[k - 1].trouble
        if case .kill = opening { w.ledger.note("opening", k) }
    }
    try w.start(at: w.plan.events[k].at + (begun.contains(k) ? 0.1 : 0), trouble: opening)
    if begun.contains(k), !done.contains(k) {
        w.ledger.note("cut", k)
        try w.settle(k)
        let bad = try halves(w, k)
        guard bad.isEmpty else { return red(k, bad) }
        switch w.plan.events[k].act {
        case .delete, .cleanup, .restore: isRetry = true
        default: k += 1
        }
    }
    var spent: [String: Double] = [:]
    var uptime: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    func timed(_ what: String, _ from: Double) { spent[what, default: 0] += uptime - from }
    defer { w.ledger.note("time", 0, spent.sorted { $0.value > $1.value }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: ",")) }
    while k < w.plan.events.count {
        var event = w.plan.events[k]
        if event.at >= until * day, !isRetry { return 11 }
        w.set(event.at + (isRetry ? 0.12 : 0))
        w.ledger.note("begin", k)
        if let only = (option("trouble") ?? ProcessInfo.processInfo.environment["WHOLE_TROUBLE"])?.split(separator: ":").map(String.init), !isRetry {
            if k == Int(only[0]), !begun.contains(k) {
                let n = Int(only[2])!
                event.trouble = only[1] == "kill" ? .kill(n, torn: false) : only[1] == "torn" ? .kill(n, torn: true) : .full(n, Int(only[3])!)
            } else { event.trouble = .none }
        }
        var isFilled = false
        if !isRetry {
            if World.disk != nil, case .full(let n, let many) = event.trouble {
                if case .restore = event.act {} else { w.fill(leaving: [0, 4_096, 65_536, 400_000, 2_000_000][many % 5]); isFilled = true; w.ledger.note("filled", k, "\(n)") }
            } else { arm(event.trouble) }
        }
        var failure: String?
        let t0 = uptime
        do { try await w.run(k) } catch { failure = "\(error)" }
        let made = Shim.seen()
        timed(event.act.name, t0)
        if args.contains("one") { w.ledger.note("writes", k, "\(made)", "\(Shim.grown())") }
        let grown = Shim.grown()
        arm(.none)
        if isFilled { w.empty() }
        if failure == nil { try w.scrubLater(k, event.trouble, Int(grown)) }
        if let failure {
            guard case .full = event.trouble, !isRetry else { return red(k, ["failed without a made-up reason: \(failure)"]) }
            w.ledger.note("full", k, failure.replacingOccurrences(of: "\n", with: " ").prefix(160).description)
            try w.settle(k)
            let bad = try halves(w, k)
            guard bad.isEmpty else { return red(k, bad) }
            switch event.act {
            case .delete, .cleanup, .restore: isRetry = true; continue
            default: break
            }
        } else {
            w.ledger.note("done", k)
            if case .restore = event.act { w.ledger.note("mac", k, "\(w.mac + 1)") }
        }
        isRetry = false
        if case .cleanup = event.act, failure == nil {
            let bad = w.limitProblems(k)
            let cleanups = w.ledger.facts.filter { $0.what == "cleaned" }.map(\.k)
            if !bad.isEmpty || w.ledger.facts.contains(where: { $0.what == "overfull" && cleanups.suffix(2).contains($0.k) }) {
                for f in w.ledger.facts where cleanups.suffix(3).contains(f.k) && ["cleaned", "filled", "full", "before", "after", "size", "first", "owes", "paid", "owesstill", "overfull", "madeup", "empty", "emptyover", "own", "limited", "took", "unlisted", "smallover", "smallmade"].contains(f.what) { print("FACT \(f.what) \(f.k) \(f.rest.joined(separator: " ").prefix(400))") }
            }
            guard bad.isEmpty else { return red(k, bad) }
        }
        switch event.act {
        case .save(let i) where w.plan.items[i].bytes > 0:
            if let f = w.ledger.facts.last(where: { $0.what == "file" }) { w.dateFiles(only: f.rest[1]) }
        case .save, .grow: break
        default: let t1 = uptime; w.dateFiles(); timed("dates", t1)
        }
        if case .restore = event.act, failure == nil {
            w.database = nil
            w.mac += 1
            try w.start(at: event.at + 1)
        }
        let looks = switch event.act {
        case .delete, .restore, .settle, .turnOff: true
        case .cleanup, .backup: (k * 7919) % 4 == 0
        case .round: w.wentBack != nil || (k * 7919) % 3 == 0
        case .save: failure != nil
        default: false
        }
        if looks || failure != nil || args.contains("look") {
            let t2 = uptime; defer { timed("check", t2) }
            let bad = try await w.check(upTo: k, thorough: false)
            if ProcessInfo.processInfo.environment["WHOLE_MEASURE"] != nil { w.ledger.note("measured", k, "\(bad.count)") } else {
                guard bad.isEmpty else { return red(k, bad) }
            }
        }
        _ = made
        switch event.act {
        case .restart: w.database = nil; return 10
        case .end:
            var bad = try await w.check(upTo: k, thorough: true)
            guard bad.isEmpty else { return red(k, bad) }
            if w.isSmallOver {
                w.set(event.at + 15)
                try w.cleanUp(k)
                bad += w.limitProblems(k)
                if w.isSmallOver { bad.append("the last cleanup ended a little over the limit, and another one right after didn't make up for it") }
            }
            let before = try w.rowFiles(), pages = try w.database.moments.count()
            w.set(event.at + 30)
            try w.cleanUp(k)
            if try w.rowFiles() != before || w.database.moments.count() != pages { bad.append("a second cleanup right after changed something") }
            if w.plan.settings.backup {
                _ = try await w.backup().run(now: Date())
                _ = try await w.backup().copyRecordings(finishedBefore: Date())
                let again = try await w.backup().copyRecordings(finishedBefore: Date())
                if again.uploaded + again.removed + again.count.waiting != 0 || again.problem != nil { bad.append("a second round right after still had work: \(again)") }
            }
            guard bad.isEmpty else { return red(k, bad) }
            return 0
        default: break
        }
        if args.contains("one") { return 0 }
        k += 1
    }
    return 0
}

func every(_ root: URL, seed: Int, day chosen: Double, side: Int, step: Int) throws -> Int32 {
    let base = root.appendingPathComponent("base-recall-hunt-data"), me = Bundle.main.executablePath!
    setenv("WHOLE_TROUBLE", "-1:none:0", 1)
    let line = try world(base, seed: seed, days: 90, programs: [(me, 0)], until: chosen)
    guard !line.contains("RED") else { print("before the day: \(line)"); return 3 }
    let plan = Plan(seed: seed, days: 90), list = Ledger(base.appendingPathComponent("list.txt"))
    var k = next(list)
    let last = plan.events.firstIndex { $0.at >= (chosen + 1) * day }!
    var jobs: [(k: Int, kind: String, n: Int, long: Int)] = [], writes = 0
    while k < last {
        try copied(base, root.appendingPathComponent("at\(k)-recall-hunt-data"))
        let run = try child(me, ["act", base.path, "\(k)", "100000", "one"])
        guard run.code == 0 || run.code == 10 else { print("the day itself: \(run.out)"); return 3 }
        let fact = Ledger(base.appendingPathComponent("list.txt")).facts.last { $0.what == "writes" && $0.k == k }!
        let made = Int(fact.rest[0])!, grown = Int(fact.rest[1])!
        writes += made
        if let only = ProcessInfo.processInfo.environment["WHOLE_ONLY_ACT"], plan.events[k].act.name != only { k += 1; continue }
        for n in stride(from: 1, through: made + 1, by: step) { jobs.append((k, "kill", n, 0)); if n % 3 == 0 { jobs.append((k, "torn", n, 0)) } }
        for n in stride(from: 1, through: grown + 1, by: step) { jobs.append((k, "full", n, [1, 4, 40][n % 3])) }
        k += 1
    }
    print("day \(Int(chosen)) of seed \(seed): \(writes) writes, \(jobs.count) trials")
    let queue = OperationQueue(), lock = NSLock()
    queue.maxConcurrentOperationCount = side
    var bad: [String: [String]] = [:], cut = 0
    for job in jobs {
        queue.addOperation {
            let place = root.appendingPathComponent("\(job.kind)\(job.k)-\(job.n)-recall-hunt-data"), list = place.appendingPathComponent("list.txt")
            var failure: String?
            do {
                try copied(root.appendingPathComponent("at\(job.k)-recall-hunt-data"), place)
                var tries = 0, from = job.k
                while true {
                    tries += 1
                    let p = try child(me, ["act", place.path, "\(from)", "100000", "one", "trouble=\(job.k):\(job.kind):\(job.n):\(max(1, job.long))"])
                    if p.killed, p.code == SIGKILL, tries < 4 { lock.withLock { cut += 1 }; continue }
                    guard [0, 10].contains(p.code) else { failure = "\(p.out.prefix(500))"; break }
                    from = plan.events.indices.first { i in i > job.k && plan.events[i].at > plan.events[job.k].at + 1800 && { if case .cleanup = plan.events[i].act { true } else { false } }() }!
                    var after = Ledger(list)
                    after.note("jump", from)
                    let q = try child(me, ["act", place.path, "\(from)", "100000", "one", "look"])
                    if ![0, 10].contains(q.code) { failure = "after the next cleanup: \(q.out.prefix(500))" }
                    break
                }
            } catch { failure = "the test itself failed: \(error)" }
            if let failure { lock.withLock { bad["\(plan.events[job.k].act.name): \(failure)", default: []].append("\(job.kind) \(job.k):\(job.n)") } }
            try? FileManager.default.removeItem(at: place)
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    for (what, at) in bad.sorted(by: { $0.value.count > $1.value.count }).prefix(20) { print("RED x\(at.count) \(what) at \(at.prefix(8))") }
    print("EVERY WRITE: \(jobs.count) trials, \(cut) stopped by a kill, \(bad.values.reduce(0) { $0 + $1.count }) red")
    return bad.isEmpty && cut > 0 ? 0 : 3
}

func next(_ w: Ledger) -> Int {
    if let last = w.facts.last, last.what == "jump" { return last.k }
    guard let last = w.facts.last(where: { $0.what == "begin" })?.k else { return 0 }
    return w.facts.contains { $0.k == last && ["done", "full"].contains($0.what) } && !w.facts.contains { $0.k == last && $0.what == "redo" } ? last + 1 : last
}

func world(_ root: URL, seed: Int, days: Int, programs: [(path: String, from: Double)], until: Double, isNew: Bool = true) throws -> String {
    if isNew { try World.make(root, seed: seed, days: days) }
    let began = Date()
    var kills = 0, now = 0
    while true {
        let list = Ledger(root.appendingPathComponent("list.txt")), k = next(list)
        let end = now + 1 < programs.count ? programs[now + 1].from : until
        let run = try child(programs[now].path, ["act", root.path, "\(k)", "\(end)"])
        if run.killed, run.code == SIGKILL { kills += 1; if kills > 2000 { return "RED seed \(seed): too many kills" }; continue }
        if [0, 10, 11].contains(run.code) { for line in run.out.split(separator: "\n") where line.hasPrefix("FACT") { print("seed \(seed) \(line)") } }
        switch run.code {
        case 10: continue
        case 11: now += 1; if now == programs.count { break }; continue
        case 0: break
        default: return "RED seed \(seed) code \(run.code)\(run.killed ? " signal" : ""):\n\(run.out.suffix(2500))"
        }
        break
    }
    let plan = Plan(seed: seed, days: days), list = Ledger(root.appendingPathComponent("list.txt"))
    func many(_ what: String) -> Int { Set(list.facts.filter { $0.what == what }.map(\.k)).count }
    func cutOff(_ what: String) -> Int { Set(list.facts.filter { $0.what == "restoredstay" && $0.rest.last == what }.map { $0.rest[0] }).count }
    let done = Set(list.facts.filter { $0.what == "done" }.map(\.k))
    let saves = done.filter { if case .save = plan.events[$0].act { true } else { false } }.count
    let restarts = done.filter { if case .restart = plan.events[$0].act { true } else { false } }.count
    let enough = saves >= 1000 && many("deleted") >= 20 && many("cleaned") >= 20 && restarts + kills >= 20 && (many("mac") >= 2 || plan.settings.fits || World.disk != nil)
    let isOpen = list.facts.last { ["overfull", "madeup"].contains($0.what) }?.what == "overfull"
    let short = Set(list.facts.filter { $0.what == "size" && $0.rest[2] == "short" }.map(\.k)).count
    let empty = list.facts.filter { $0.what == "empty" }.compactMap { Int64($0.rest[0]) }.max() ?? 0
    let over = list.facts.filter { $0.what == "emptyover" }.compactMap { Int64($0.rest[0]) }.max() ?? 0
    let isSmallOpen = list.facts.last { ["smallover", "smallmade"].contains($0.what) }?.what == "smallover"
    let small = list.facts.filter { $0.what == "smallover" }.map { "\($0.k):\($0.rest[0])" }, left = Set(list.facts.filter { $0.what == "known" }.map { $0.rest[0] }).count
    let looks = list.facts.filter { $0.what == "looks" }, last = looks.last?.rest ?? Array(repeating: "0", count: 9)
    let checked = "KNOWN: \(left), in the journal too: \(Set(list.facts.filter { $0.what == "known" && $0.rest.last == "journal" }.map { $0.rest[0] }).count). Small amounts over the limit, made up for by the next cleanup: \(small.isEmpty ? "0" : small.joined(separator: " ")), most \(list.facts.filter { $0.what == "smallover" }.compactMap { Int($0.rest[0]) }.max() ?? 0). CHECKED in \(looks.count) looks, the last with texts here \(last[0]), deleted \(last[1]), expired \(last[2]); recordings here \(last[3]), deleted \(last[4]), expired \(last[5]), taken by the limit \(last[6]); from before the last restore \(last[7]) texts and \(last[8]) recordings; the limit \(many("limited"))"
    let good = isSmallOpen ? "RED not shown, no cleanup came after one that ended a little over the limit:" : isOpen ? "RED not checked, no later cleanup got under the limit:" : ProcessInfo.processInfo.environment["WHOLE_FULL_MAY_WAIT"] == nil ? "GREEN" : "HINT"
    return "\(enough ? good : days < 90 || until < Double(days) ? "SHORT" : "RED too little") seed \(seed) \(plan.harsh ? "harsh" : "calm") backup \(plan.settings.backup) limit \(plan.settings.limit ?? 0): \(saves) saves, \(many("deleted")) deletes, \(many("cleaned")) cleanups, \(many("wait")) waited, \(restarts) restarts, \(kills) kills, \(many("full")) full disks, \(many("mac")) restores, \(many("left")) cleanups by limit, \(many("settledsave") + many("settledgrow")) unsure settled, \(many("leftover")) left for the cleanup, \(many("restoredstay")) stay on a restored Mac (save cut off: \(cutOff("save")), delete cut off: \(cutOff("delete")), cleanup cut off: \(cutOff("cleanup"))), \(many("meanwhile")) went before the copy came back, \(many("odd")) odd after an older restore, \(many("aftercopy")) looks with later copies on Drive, \(many("waiting")) waited for an entry, \(many("partial")) half-written, \(many("rawleft")) unconfirmed texts in raw pages, \(many("overfull")) cleanups over the limit on a full disk, \(many("madeup")) made up for it, \(many("limited")) where the limit had to work and was checked afterwards, \(many("emptyover")) over it only by empty pages (at most \(over) bytes over, at most \(empty) bytes empty after a cleanup), \(short) cleanups where Recall said it can't reach the limit, \(many("owes")) scrubs that needed a second try, \(many("owesstill")) still open after it, \(many("copy")) database copies read, \(many("opening")) killed while opening, \(Int(Date().timeIntervalSince(began))) s. \(checked)"
}

func copied(_ from: URL, _ to: URL) throws {
    guard clonefile(from.path, to.path, 0) == 0 || copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_RECURSIVE)) == 0 else { throw Odd("copy: \(errno)") }
}

func wayBack(_ root: URL, seed: Int, kind: String, first: String, then second: String, from start: Double, to end: Double) throws -> String {
    let before = try world(root, seed: seed, days: 90, programs: [(first, 0)], until: start)
    guard before.hasPrefix("SHORT") else { return "before the copy: \(before)" }
    let list = root.appendingPathComponent("list.txt"), kept = root.appendingPathComponent("kept")
    let mac = Int(Ledger(list).facts.last { $0.what == "mac" }?.rest[0] ?? "0")!
    let data = root.appendingPathComponent("mac-\(mac)/data"), file = data.appendingPathComponent(RecallDatabase.fileName)
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
    let closing = try child(first, ["close", root.path])
    guard closing.code == 0 else { return "RED closing: \(closing.out)" }
    try copied(root.appendingPathComponent("mac-\(mac)"), kept.appendingPathComponent("mac"))
    try copied(list, kept.appendingPathComponent("list.txt"))
    try MediaSweep.files(under: data.appendingPathComponent(MediaFolder.folderName)).map { MediaFolder.folderName + "/" + $0 }.joined(separator: "\n")
        .write(to: root.appendingPathComponent("copyfiles.txt"), atomically: true, encoding: .utf8)
    var info = stat()
    lstat(file.path, &info)
    let middle = try world(root, seed: seed, days: 90, programs: [(first, 0)], until: start + 2, isNew: false)
    guard middle.hasPrefix("SHORT") else { return "in the two days: \(middle)" }
    let closing2 = try child(first, ["close", root.path])
    guard closing2.code == 0 else { return "RED closing: \(closing2.out)" }
    try copied(list, root.appendingPathComponent("late.txt"))
    let mac2 = Int(Ledger(list).facts.last { $0.what == "mac" }?.rest[0] ?? "0")!
    guard mac2 == mac else { return "SKIPPED seed \(seed): a restore fell into the two days" }
    let old = kept.appendingPathComponent("mac/data/" + RecallDatabase.fileName)
    for ending in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + ending) }
    switch kind {
    case "copy":
        try FileManager.default.moveItem(at: root.appendingPathComponent("mac-\(mac)"), to: root.appendingPathComponent("aside"))
        try FileManager.default.moveItem(at: kept.appendingPathComponent("mac"), to: root.appendingPathComponent("mac-\(mac)"))
        for name in try FileManager.default.contentsOfDirectory(atPath: data.path) where ["full-backup.json", "personal-remote-mcp.json"].contains(name) || name.hasPrefix("visual-") && name.hasSuffix(".json") {
            try FileManager.default.removeItem(at: data.appendingPathComponent(name))
        }
    case "into":
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(contentsOf: old))
        try handle.close()
    case "replace", "today":
        try FileManager.default.removeItem(at: file)
        try copied(old, file)
        var now = stat()
        lstat(file.path, &now)
        var want = attrlist(), born = info.st_birthtimespec
        if kind == "today" { let world = try World(root); born = timespec(tv_sec: Int(world.info.zero + (start + 2) * day), tv_nsec: 0) }
        want.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        want.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        guard setattrlist(file.path, &want, &born, MemoryLayout<timespec>.size, 0) == 0 else { throw Odd("date") }
    default: throw Odd("kind")
    }
    try FileManager.default.removeItem(at: list)
    try copied(kept.appendingPathComponent("list.txt"), list)
    let plan = Plan(seed: seed, days: 90)
    var ledger = Ledger(list)
    try driveMarks(World(root)).joined(separator: "\n").write(to: root.appendingPathComponent("drivemarks.txt"), atomically: true, encoding: .utf8)
    if let day = ProcessInfo.processInfo.environment["WHOLE_DELETE_BACK"], Double(day) != start { throw Odd("WHOLE_DELETE_BACK is \(day), but the way back starts from \(start)") }
    if kind == "copy" { ledger.note("backupoff", 0, option("again").map { $0 == "yes" ? "again" : "stays" } ?? (seed % 2 == 0 ? "stays" : "again")) }
    try World(root).drive.files().map(\.name).joined(separator: "\n").write(to: root.appendingPathComponent("driveatback.txt"), atomically: true, encoding: .utf8)
    ledger.note("jump", plan.events.firstIndex { $0.at >= (start + 2) * day + 60 }!)
    if kind != "copy" { setenv("WHOLE_MEASURE", "1", 1) }
    let after = try world(root, seed: seed, days: 90, programs: [(second, 0)], until: end, isNew: false)
    let tally = try child(second, ["tally", root.path, "\(start)", "\(start + 2)"])
    guard args.contains("press") else { return "\(kind) seed \(seed) day \(Int(start)): \(after)\n    \(tally.out)" }
    let press = try child(second, ["press", root.path])
    return "\(kind) seed \(seed) day \(Int(start)): \(after)\n    \(tally.out)\n    \(press.out)\(press.code == 0 ? "" : " RED press code \(press.code)")"
}

func driveMarks(_ w: World) -> [String] {
    w.drive.files().map { f in "\(f.id) \(SHA256.hash(data: f.data).map { String($0, radix: 16) }.joined())" }
}

func tally(_ from: Double, _ to: Double) throws -> String {
    let w = try World(root), late = Ledger(root.appendingPathComponent("late.txt"))
    let k = next(w.ledger) - 1
    try w.start(at: w.plan.events[k].at + 1)
    let rows = try w.rowFiles(), names = w.drive.names()
    var listed = 0, here = 0, there = 0, all = 0, expected = 0
    for f in late.facts where f.what == "file" && w.plan.events[f.k].at >= from * day && w.plan.events[f.k].at < to * day {
        all += 1
        if rows.contains(f.rest[1]) { listed += 1 }
        if FileManager.default.fileExists(atPath: w.data.appendingPathComponent(f.rest[1]).path) { here += 1 }
        if names.contains(where: { $0.hasSuffix(f.rest[1]) }) { there += 1 }
    }
    let b = w.believe(upTo: k)
    var missing = 0
    let words = World.found(in: Data(try w.column("SELECT window_title FROM moments UNION ALL SELECT text FROM transcript_segments UNION ALL SELECT note FROM pins").joined(separator: "\n").utf8))
    for i in w.plan.items.indices where w.plan.items[i].start < from * day {
        if b.words[i] == .here { expected += 1; if !words.contains(w.plan.items[i].word) { missing += 1 } }
    }
    var after = ""
    if let back = w.ledger.facts.last(where: { $0.what == "jump" })?.k, let was = try? String(contentsOf: root.appendingPathComponent("driveatback.txt"), encoding: .utf8) {
        let atBack = Set(was.split(separator: "\n").map(String.init)), now = Set(names)
        var paths: [Int: String] = [:]
        for f in w.ledger.facts where f.what == "file" { paths[Int(f.rest[0])!] = f.rest[1] }
        func count(_ why: String) -> (all: Int, was: Int, older: Int, newer: Int) {
            let list = w.plan.items.indices.filter { i in if case .gone(let said) = b.files[i], said.hasPrefix(why), let n = said.split(separator: " ").last.flatMap({ Int($0) }) { n >= back } else { false } }.compactMap { paths[$0] }
            return (list.count, list.filter { p in atBack.contains { $0.hasSuffix(p) } }.count, list.filter { p in atBack.contains { $0.hasSuffix(p) && now.contains($0) } }.count, list.filter { p in now.contains { $0.hasSuffix(p) && !atBack.contains($0) } }.count)
        }
        let marks = Set(((try? String(contentsOf: root.appendingPathComponent("drivemarks.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        let changed = marks.subtracting(driveMarks(w)).count
        let deleted = count("deleted"), expired = count("past its date")
        after = "\n    after going back: \(deleted.all) recordings deleted, \(deleted.was) of them were in the older backup when going back, \(deleted.older) are still there, \(deleted.newer) in a newer one. \(expired.all) expired, \(expired.was) of them were in the older backup, \(expired.older) are still there, \(expired.newer) in a newer one. \(atBack.subtracting(now).count) of \(atBack.count) files gone from the older backup, \(changed) of \(marks.count) gone or changed. Turned on again: \(w.ledger.facts.contains { $0.what == "onagain" } ? "yes" : "no"). Missing by round: \(w.ledger.facts.filter { $0.what == "round" && $0.k >= back }.map { $0.rest[3] }.joined(separator: " "))"
    }
    return "from the two days: \(all) recordings, now \(listed) listed, \(here) files here, \(there) on Drive. From before: \(expected) texts expected, \(missing) missing" + after
}

func press() async throws -> Int32 {
    let w = try World(root), k = next(w.ledger) - 1
    try w.start(at: w.plan.events[k].at + 1)
    let isAgain = w.ledger.facts.contains { $0.what == "onagain" }, b = w.believe(upTo: k)
    let atBack = Set(try String(contentsOf: root.appendingPathComponent("drivemarks.txt"), encoding: .utf8).split(separator: "\n").map { String($0.split(separator: " ")[0]) })
    var paths: [Int: String] = [:]
    for f in w.ledger.facts where f.what == "file" { paths[Int(f.rest[0])!] = f.rest[1] }
    func gone(_ s: State, _ why: String) -> Bool { if case .gone(let said) = s { said.hasPrefix(why) } else { false } }
    func words(_ why: String) -> Set<String> {
        Set(w.plan.items.indices.filter { gone(b.words[$0], why) }.map { w.plan.items[$0].word }).union(w.plan.items.indices.filter { gone(b.later[$0], why) }.map { w.plan.items[$0].laterWord })
    }
    func files(_ why: String) -> [String] { w.plan.items.indices.filter { gone(b.files[$0], why) }.compactMap { paths[$0] } }
    func onDrive(_ list: [String]) -> Int { let names = w.drive.names(); return list.filter { p in names.contains { $0.hasSuffix(p) } }.count }
    var bad: [String] = [], line = ""
    let deleted = files("deleted"), expired = files("past its date")
    let before = "\(onDrive(deleted)) deleted and \(onDrive(expired)) expired recordings on Drive"
    if isAgain {
        if w.database.hasPendingPurge { _ = try w.database.purgeDeletedContent() }
        w.set(w.clock + 60)
        func history() -> [FakeGoogleDrive.Stored] { w.drive.files().filter { $0.name.hasPrefix("backup/") && $0.name.contains("/history/") } }
        let earlier = history().filter { !atBack.contains($0.id) }
        _ = try await w.backup().run(now: Date())
        for _ in 0..<3 { w.set(w.clock + 60); if try await w.backup().copyRecordings(finishedBefore: Date()).count.waiting == 0 { break } }
        var asked = 0
        if ProcessInfo.processInfo.environment["WHOLE_NO_PRESS"] == nil {
            let offered = try w.backup().hasOldMacsBackup()
            if !offered { bad.append("the older backup isn't offered for removal") }
            var agreed = OlderBackupExtras()
            for n in 0..<4 {
                do { try await w.backup().removeOldMacsBackup(agreedTo: agreed); break } catch FullBackupError.oldMacHoldsMore(let extras) where n < 3 { agreed = extras; asked += 1 }
            }
        }
        w.set(w.clock + 60)
        let round = try await w.backup().copyRecordings(finishedBefore: Date())
        if ProcessInfo.processInfo.environment["WHOLE_OLD_STATE"] != nil { guard !earlier.isEmpty else { throw Odd("not planted: there is no earlier state") }; for f in earlier { w.drive.add(f.name, f.data) } }
        let left = w.drive.files().filter { atBack.contains($0.id) }.count
        let states = Set(history().filter { $0.name.hasSuffix("/manifest") }.map { String($0.name.dropLast("manifest".count)) })
        let others = history().filter { f in !states.contains { f.name.hasPrefix($0) } }
        if states.count != 1 || history().filter({ $0.name.hasSuffix("/manifest") }).count != 1 { bad.append("\(states.count) states of the backup are on Drive instead of one") }
        if !others.isEmpty { bad.append("\(others.count) history files belong to no finished state, such as \(others[0].name.prefix(60))") }
        line = "removed the older backup after \(asked) questions: before \(before), now \(onDrive(deleted)) and \(onDrive(expired)). \(left) of \(atBack.count) old files left. Missing: \(round.count.missing). \(states.count) state of the new backup, \(history().count) history files"
        if left > 0 { bad.append("\(left) files of the older backup are left") }
        if onDrive(deleted) > 0 { bad.append("deleted recordings are left on Drive") }
        if onDrive(expired) > 0 { bad.append("expired recordings are left on Drive") }
        if round.count.missing > 0 || round.count.waiting > 0 || round.problem != nil { bad.append("the round afterwards: \(round)") }
        w.ledger.note("round", k, "\(round.uploaded)", "\(round.removed)", "\(round.count.waiting)", "\(round.count.missing)")
        bad += try await w.check(upTo: k, thorough: false, freshRound: true)
    } else { line = "backup stayed off: \(before)" }
    let folder = w.folder(w.mac + 1), drive = w.drive, store = w.keys(w.mac + 1)
    try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
    var restore = FullRestore(dataDirectory: folder, keyStore: store, connect: { drive.client })
    restore.sleep = { _ in }
    do { _ = try await restore.run(code: w.code) } catch {
        print(line + "\nRED press: " + (bad.prefix(6) + ["the fresh restore says: \(error)"]).joined(separator: " | "))
        return 3
    }
    let raw = try RawPages(key: store.readKey(named: .database)!).plain(in: folder.appendingPathComponent(RecallDatabase.fileName))
    let found = raw.reduce(into: Set<String>()) { $0.formUnion(World.found(in: $1)) }
    let old = found.intersection(words("deleted")).count, past = found.intersection(words("past its date")).count
    line += ". A fresh restore from Drive holds \(old) deleted and \(past) expired texts, \(found.count) texts in all"
    if isAgain, old + past > 0 { bad.append("deleted or expired texts come back from Drive") }
    if found.isEmpty { bad.append("the fresh restore is empty") }
    print(line + (bad.isEmpty ? "" : "\nRED press: " + bad.prefix(6).joined(separator: " | ")))
    return bad.isEmpty ? 0 : 3
}

func programs() -> [(path: String, from: Double)] {
    option("programs")?.split(separator: ",").map { let p = $0.split(separator: "@"); return (String(p[0]), Double(p[1])!) } ?? [(Bundle.main.executablePath!, 0)]
}

switch args[1] {
case "act":
    do { exit(try await act(Int(args[3])!, until: Double(args[4])!)) } catch { print("the test itself failed: \(error)"); exit(4) }
case "worlds":
    let seeds = args[3].split(separator: "-").map { Int($0)! }, days = Int(option("days") ?? "90")!
    let list = Array(seeds[0]...seeds.last!), lock = NSLock(), keep = args.contains("keep")
    let until = Double(option("until") ?? "100000")!
    var reds = 0
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = Int(option("side") ?? "4")!
    let began = Date()
    for seed in list {
        queue.addOperation {
            let place = root.appendingPathComponent("w\(seed)-recall-hunt-data")
            let line = (try? world(place, seed: seed, days: days, programs: programs(), until: until)) ?? "RED seed \(seed): the test itself failed"
            lock.withLock { print(line); if line.hasPrefix("RED") { reds += 1 } }
            if !keep, !line.hasPrefix("RED") { try? FileManager.default.removeItem(at: place) }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    print("\(list.count) worlds, \(reds) red, \(Int(Date().timeIntervalSince(began))) s")
    exit(reds == 0 ? 0 : 3)
case "every":
    do { exit(try every(root, seed: Int(args[3])!, day: Double(args[4])!, side: Int(option("side") ?? "4")!, step: Int(option("step") ?? "1")!)) } catch { print("the test itself failed: \(error)"); exit(4) }
case "close":
    do {
        let w = try World(root)
        try w.start(at: w.plan.events[max(0, next(w.ledger) - 1)].at + 0.5)
        w.dateFiles()
        w.database = nil
        exit(0)
    } catch { print("\(error)"); exit(4) }
case "press":
    do { exit(try await press()) } catch { print("RED press: \(error)"); exit(4) }
case "tally":
    do { print(try tally(Double(args[3])!, Double(args[4])!)); exit(0) } catch { print("\(error)"); exit(4) }
case "ways":
    let seeds = args[3].split(separator: "-").map { Int($0)! }, start = Double(option("from") ?? "40")!, end = Double(option("to") ?? "46")!
    let queue = OperationQueue(), lock = NSLock(), keep = args.contains("keep")
    queue.maxConcurrentOperationCount = Int(option("side") ?? "4")!
    let both = programs(), kind = option("kind")!
    var bad = 0
    for seed in seeds[0]...seeds.last! {
        queue.addOperation {
            let place = root.appendingPathComponent("\(kind)\(seed)-recall-hunt-data")
            let line = (try? wayBack(place, seed: seed, kind: kind, first: both[0].path, then: both[1].path, from: start, to: end)) ?? "RED \(kind) seed \(seed): the test itself failed"
            lock.withLock { print(line); if line.contains("RED") { bad += 1 } }
            if !keep, !line.contains("RED") { try? FileManager.default.removeItem(at: place) }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    print("\(kind): \(bad) red")
    exit(bad == 0 ? 0 : 3)
case "plan":
    let plan = Plan(seed: Int(args[3])!, days: 90)
    print(plan.items.count, plan.events.count, Dictionary(grouping: plan.events) { $0.act.name }.mapValues(\.count))
case "empty":
    do { try emptyPages(root, records: Int(args[3])!, how: args[4]); exit(0) } catch { print("the test itself failed: \(error)"); exit(4) }
default: fatalError()
}
