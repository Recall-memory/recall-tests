import Foundation
import RecallCore
import RecallScreen

@testable import RecallKit
@testable import RecallStorage

let slips = [
    "nothing planted", "a page that should stay vanishes", "a page that should stay loses one line", "a pin that should stay vanishes",
    "a deleted line comes back", "only a deleted page's title comes back", "a deleted line stays in the raw pages", "a deleted word stays in the search index",
    "a deleted pin comes back", "a delete reaches ten minutes too far back", "a delete begins two minutes too late", "the open page stays",
    "a page stays and nothing says so", "text from a window on Never Recorded is saved", "a whole visit isn't saved", "text from a pause is saved", "one letter of a kept line changes", "the search index is damaged",
]

private enum S { case here, gone, unsure }

private enum Break: String { case none, pause, away, unrecorded, own, blind, restart, delete }

private struct Seen { var first: Double; var last: Double; var state = S.here }

private struct Visit {
    var window: Int
    var key: String
    var isChat: Bool
    var session: Int
    var start: Double
    var leave: Double
    var changed: Double
    var after = Break.none
    var seen: [String: Seen] = [:]
    var isGone: Bool { seen.values.allSatisfy { $0.state == .gone } }
}

private struct PinFact { var token: String; var time: Double; var visit: Int; var state = S.here }

private struct Window {
    enum Kind { case still, growing, chat, invoice, terminal }
    var kind: Kind
    var app: String
    var title: String
    var url: String?
    var key: String
    var names: [String]
    var lines: [String]
    var shown: ArraySlice<String> { kind == .chat ? lines.suffix(30) : lines[...] }
}

private final class MadeUpScreen: ScreenSnapshotProvider, @unchecked Sendable {
    var base = 0.0
    var now = 0.0
    var look: ScreenSnapshot?
    var isRecallInFront = false
    var isAway = false
    func snapshot() -> ScreenSnapshot? { look }
    func date(_ t: Double) -> Date { Date(timeIntervalSince1970: base + t) }
}

private final class MinutesKeys: KeyStore, @unchecked Sendable {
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

private struct Red: Error { var lines: [String] }

private final class Minutes {
    let folder: URL, slip: Int, days: Int, keys = MinutesKeys(), screen = MadeUpScreen()
    var r: RNG
    var database: RecallDatabase
    var source: ScreenTextSource
    var windows: [Window] = []
    var visits: [Visit] = []
    var pins: [PinFact] = []
    var line: [String: String] = [:]
    var forbidden = Set<String>()
    var current: Int?
    var breaks: [(from: Double, to: Double, why: Break)] = []
    var session = 0, sessionBegan = 0.0
    var t = 0.0
    var planned: [(at: Double, minutes: Int, byApp: Bool)] = []
    var count: [String: Int] = [:]
    var planted = "", expected = ""
    var isOff = false
    var made = 0
    var about = ""
    var history: [String] = []
    var resets: [Double] = []

    static let every = 10.0
    static let fillers = ["paper", "river", "window", "garden", "morning", "letter", "music", "corner", "table", "winter", "yellow", "station", "bridge", "simple", "quiet", "forest"]

    init(_ root: URL, seed: Int, days: Int, slip: Int) throws {
        precondition(root.path.contains("recall-hunt-data"))
        self.slip = slip
        self.days = days
        folder = root.appendingPathComponent("minutes-\(seed)-\(slip)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        r = RNG(s: UInt64(seed) &* 7_000_003 &+ 29)
        screen.base = ProcessInfo.processInfo.environment["MINUTES_BASE"].flatMap { Double($0) } ?? (Date().timeIntervalSince1970 - Double(days + 2) * day).rounded(.down)
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        source = Self.source(screen, database)
    }

    static func source(_ screen: MadeUpScreen, _ database: RecallDatabase) -> ScreenTextSource {
        let pipeline = CapturePipeline(
            provider: screen, store: database.moments, exclusions: ExclusionList(bundleIDs: ["test.Vault"], hosts: [], privateWindowMarkers: []),
            shortestUpdateGap: 30, clock: { screen.date(screen.now) })
        pipeline.startLooking()
        pipeline.expectReads(every: 2)
        return ScreenTextSource(pipeline: pipeline, interval: 2, isTrusted: { true }, isAway: { screen.isAway })
    }

    func add(_ what: String, _ n: Int = 1) { count[what, default: 0] += n }

    func token() -> String {
        made += 1
        let letters = Array("bcdfghjklm")
        return "zw" + String(format: "%06d", made).map { String(letters[Int(String($0))!]) }.joined() + "x"
    }

    func newLine() -> String {
        let name = token()
        line[name] = name + " " + (0..<r.some(4...9)).map { _ in Self.fillers.randomElement(using: &r)! }.joined(separator: " ")
        return name
    }

    func newWindow() -> Int {
        let u = r.some(0.0...1.0), title = token(), app = ["Notes", "Mail", "Terminal", "Browser"].randomElement(using: &r)!
        let kind: Window.Kind = u < 0.35 ? .still : u < 0.6 ? .growing : u < 0.75 ? .chat : u < 0.9 ? .invoice : .terminal
        let address = r.chance(0.4) ? token() : nil
        let n = kind == .chat ? r.some(5...60) : kind == .invoice ? r.some(12...30) : r.some(1...40)
        windows.append(
            Window(
                kind: kind, app: app, title: "\(title) page", url: address.map { "https://example.test/\($0)" }, key: "\(app)|\(title)|\(address ?? "")",
                names: [title] + (address.map { [$0] } ?? []), lines: (0..<n).map { _ in newLine() }))
        return windows.count - 1
    }

    func snapshot(_ w: Window) -> ScreenSnapshot {
        var s = ScreenSnapshot(appName: w.app, bundleID: "test.\(w.app)", windowTitle: w.title, url: w.url, text: w.shown.map { line[$0]! }.joined(separator: "\n"), capturedAt: screen.date(t))
        s.isNewestPart = w.kind == .chat
        return s
    }

    func leave(_ why: Break, at time: Double) {
        if let c = current {
            let shown = Set(windows[visits[c].window].shown)
            visits[c].leave = time
            for name in visits[c].seen.keys where shown.contains(name) || windows[visits[c].window].names.contains(name) { visits[c].seen[name]!.last = time }
            visits[c].after = why
            current = nil
        }
        if why != .none, let v = visits.indices.last, visits[v].after == .none { visits[v].after = why }
    }

    func tick(_ w: Int?) async throws {
        screen.now = t
        if session >= 0, sessionBegan < 0 { sessionBegan = t }
        if let w {
            screen.look = snapshot(windows[w])
            if current == nil || visits[current!].window != w {
                leave(.none, at: t - 0.5)
                visits.append(Visit(window: w, key: windows[w].key, isChat: windows[w].kind == .chat, session: session, start: t, leave: t, changed: t))
                current = visits.count - 1
                add("visits")
                if slip == 14, t > Double(days) * day / 2, windows[w].kind == .still { planted = slips[14]; expected = windows[w].lines[0]; isOff = true }
            }
            let c = current!
            var fresh = false
            for name in windows[w].names + windows[w].shown {
                if visits[c].seen[name] == nil { visits[c].seen[name] = Seen(first: t, last: t); fresh = true } else { visits[c].seen[name]!.last = t }
            }
            if fresh { visits[c].changed = t }
            visits[c].leave = t
        }
        add("reads")
        if isOff { return }
        if case .failed(let problem) = await source.tick() { throw Red(lines: ["a read failed: \(problem)"]) }
    }

    func stay(_ w: Int, for seconds: Double, growing: Bool = true) async throws {
        let end = t + seconds
        var next = t + r.some(15.0...120.0)
        while t < end {
            if growing, [.growing, .chat].contains(windows[w].kind), t >= next {
                for _ in 0..<r.some(1...3) {
                    windows[w].lines.append(newLine())
                    if windows[w].kind == .chat, windows[w].lines.count > 30, let c = current { visits[c].seen[windows[w].lines[windows[w].lines.count - 31]]?.last = t }
                }
                next = t + (r.chance(0.5) ? r.some(10.0...50.0) : r.some(65.0...400.0))
            }
            try await tick(w)
            if r.chance(0.004), let c = current {
                let name = token()
                try database.pins.insert(Pin(time: screen.date(t + 1), app: windows[w].app, title: windows[w].title, url: windows[w].url, note: "\(name) pinned"))
                pins.append(PinFact(token: name, time: t + 1, visit: c))
                add("pins")
            }
            t += Self.every
            try await deleteIfPlanned()
        }
        leave(.none, at: t - r.some(0.5...9.5))
        if isOff { try check("after a visit nobody saved", purged: false) }
    }

    func hidden(_ why: Break, for seconds: Double) async throws {
        let began = t, name = token()
        forbidden.insert(name)
        leave(why, at: t - 0.5)
        screen.now = t
        switch why {
        case .pause: await source.apply(RecordingState(paused: true))
        case .away: screen.isAway = true
        default: break
        }
        let secret = ScreenSnapshot(appName: "Vault", bundleID: why == .unrecorded ? "test.Vault" : "test.Notes", windowTitle: "\(name) hidden", text: "\(name) must never be saved", capturedAt: screen.date(t))
        if slip == 13 && why == .unrecorded || slip == 15 && why == .pause, planted.isEmpty, t > Double(days) * day / 2 {
            planted = slips[slip]; expected = name
            try database.moments.insert(Moment(timestamp: screen.date(t - 9 * day), appName: "Notes", bundleID: "test.Notes", windowTitle: "page", text: secret.text, source: .accessibility))
        }
        while t < began + seconds {
            screen.look = why == .blind || why == .own ? nil : secret
            screen.look?.capturedAt = screen.date(t)
            screen.isRecallInFront = why == .own
            try await tick(nil)
            t += Self.every
            try await deleteIfPlanned()
        }
        screen.isRecallInFront = false
        screen.isAway = false
        screen.now = t
        if why == .pause { await source.apply(RecordingState()) }
        breaks.append((began, t, why))
        add("break: \(why.rawValue)")
    }

    func restart(crash: Bool) async throws {
        let c = current
        leave(.restart, at: t - 0.5)
        screen.now = t
        if !crash { await source.stop() } else if let c = c ?? visits.indices.last {
            for (name, s) in visits[c].seen where s.first > t - 45 && s.state == .here { visits[c].seen[name]!.state = .unsure }
        }
        let began = t
        t += r.some(5.0...90.0)
        session += 1
        sessionBegan = -1
        database = try RecallDatabase(databaseURL: folder.appendingPathComponent(RecallDatabase.fileName), keyStore: keys)
        source = Self.source(screen, database)
        breaks.append((began, t, .restart))
        add(crash ? "crashes" : "restarts")
    }

    func deleteIfPlanned() async throws {
        while let n = planned.firstIndex(where: { $0.at <= t }) {
            let p = planned.remove(at: n), after = t
            t -= r.some(1.3...8.7)
            leave(.delete, at: t - 0.2)
            try await delete(minutes: p.minutes, byApp: p.byApp)
            t = after
        }
    }

    func isCopy(_ p: Visit, of later: Set<String>, next: Visit) -> Bool {
        if p.isChat { return true }
        let own = p.seen.keys.filter { !windows[p.window].names.contains($0) }, missing = own.filter { !later.contains($0) }.count
        if missing <= max(1, own.count / 10) { return true }
        return next.start - p.changed < 75 && missing * 2 <= own.count
    }

    enum Same { case no, maybe, yes }

    func same(_ p: Int, _ next: Int) -> Same {
        let a = visits[p], b = visits[next]
        guard next == p + 1, a.window == b.window, a.session == b.session, !resets.contains(where: { $0 > a.leave - 1 && $0 <= b.start }) else { return .no }
        if a.isChat { return .maybe }
        guard Set(a.seen.filter { $0.value.last >= a.leave }.keys) == Set(b.seen.filter { $0.value.first <= b.start }.keys) else { return b.start - a.changed < 75 ? .maybe : .no }
        return a.after != .none && a.changed > a.leave - 45 ? .maybe : .yes
    }

    func isMerged(_ p: Int) -> Bool { p > 0 && !visits[p - 1].isGone && visits[p - 1].window == visits[p].window && same(p - 1, p) == .maybe }

    func isUnclear(_ v: Int) -> Bool { visits[v].seen.values.contains { $0.state == .unsure } }

    func mark(_ v: Int, _ state: S) {
        for name in visits[v].seen.keys where visits[v].seen[name]!.state != .gone { visits[v].seen[name]!.state = state }
        for n in pins.indices where pins[n].visit == v && pins[n].state != .gone { pins[n].state = state }
    }

    func delete(minutes: Int, byApp: Bool) async throws {
        let start = t - Double(minutes) * 60, isKnown = byApp && sessionBegan >= 0 && sessionBegan <= start
        var mustSay: [Int] = [], taken: [Int] = []
        let open = visits.lastIndex { $0.start <= start && $0.leave + Self.every >= start }
        let isOpen = open.map { visits[$0].leave >= start } ?? false
        let before = visits.lastIndex { $0.start <= start }
        let pause = breaks.last { $0.from - 1 <= start && start <= $0.to + Self.every }?.why
        var from: Int?, isSure = false
        let goneBefore = Set(visits.indices.filter { visits[$0].isGone })
        history.append("\(Int(t)) \(minutes) min \(byApp ? "menu" : "command")")
        if let v = open, visits[v].isGone {
            add("began on a page an earlier delete took")
        } else if let v = open {
            from = v
            isSure = isOpen && isKnown && !visits[v].isChat && !isUnclear(v)
            add(isKnown ? (visits[v].isChat ? "began in an open chat" : "began on an open page") : byApp ? "began before Recall's start" : "began on a page Recall's command can't know")
            let isPartOfAChat = visits[v].isChat && visits[v].seen.values.contains { $0.first >= start }
            if !isKnown, isOpen {
                if !isPartOfAChat { mustSay.append(v) }
            }
        } else if let v = before, !visits[v].isGone {
            let later = visits.indices.filter { $0 > v && visits[$0].key == visits[v].key && !visits[$0].isGone }
            add("began in a break: \(pause?.rawValue ?? "none")")
            if let again = later.first {
                from = v
                let next = visits.indices.first { $0 > v && !visits[$0].isGone }
                let names = Set(visits[again].seen.keys)
                isSure = isKnown && again == next && !visits[v].isChat && !visits[again].isChat && visits[v].session == session
                    && pause != .blind && pause != .restart && (visits[again].start - visits[v].leave < 3400 || same(v, again) == .yes) && !isUnclear(v) && !isUnclear(again) && visits[v].seen.keys.allSatisfy(names.contains)
            }
            if [.blind, .restart].contains(pause), visits[v].after == pause { mustSay.append(v) }
        }
        if let v = from {
            mark(v, isSure ? .gone : .unsure)
            if visits[v].isChat {
                for name in visits[v].seen.keys where visits[v].seen[name]!.first >= start { visits[v].seen[name]!.state = .gone }
            }
            var next = v, shown = Set(visits[v].seen.keys), p = v - 1
            while p >= 0 {
                defer { p -= 1 }
                if visits[p].isGone { continue }
                guard visits[p].key == visits[next].key, visits[next].start - visits[p].leave <= 3615 || same(p, next) != .no, same(p, next) != .no || isCopy(visits[p], of: shown, next: visits[next]) else { break }
                let isSame = visits[p].seen.keys.allSatisfy(shown.contains)
                let end = visits[p].session == session && visits[p].changed == visits[p].start ? visits[p].leave : visits[p].start
                if isSure, isSame, !visits[p].isChat, !isUnclear(p), !isMerged(p), same(p, next) == .yes && visits[p].changed == visits[p].start || visits[v].changed - end < 3400 { mark(p, .gone); add("same page before it, must go") } else { isSure = false; mark(p, .unsure); taken.append(p) }
                shown.formUnion(visits[p].seen.keys)
                next = p
            }
        }
        for v in visits.indices where visits[v].start >= start {
            guard v > 0, !visits[v - 1].isGone, same(v - 1, v) != .no else { mark(v, .gone); continue }
            for name in visits[v].seen.keys where visits[v].seen[name]!.state != .gone { visits[v].seen[name]!.state = visits[v].seen[name]!.first > visits[v].start ? .gone : .unsure }
        }
        about = "began at \(Int(start)), break \(pause?.rawValue ?? "none"), open \(open.map(String.init) ?? "-"), last before \(before.map(String.init) ?? "-"), from \(from.map(String.init) ?? "-"), sure \(isSure), known \(isKnown)"
        for n in pins.indices where pins[n].time >= start { pins[n].state = .gone }

        screen.now = t
        resets.append(t)
        await source.discardBuffered()
        var says = false
        let second = try RecallDatabase(databaseURL: folder.appendingPathComponent(RecallDatabase.fileName), keyStore: keys)
        func deleter(_ byApp: Bool) -> RecentDeleter { RecentDeleter(database: byApp ? database : second, mediaFolder: MediaFolder(dataDirectory: folder)) }
        let isLate = t > Double(days) * day / 2 && planted.isEmpty
        let report: DeletionReport
        if slip == 9, isLate, let v = visits.indices.last(where: { visits[$0].leave < start - 60 && visits[$0].start > start - 540 && visits[$0].seen.values.contains { $0.state == .here } }), let name = visits[v].seen.first(where: { $0.value.state == .here && isOnly($0.key, v) })?.key {
            planted = slips[9]; expected = name
            report = try deleter(byApp).delete(from: screen.date(start - 600), to: .distantFuture)
        } else if slip == 10, isLate, let v = visits.indices.first(where: { visits[$0].start >= start && visits[$0].leave < start + 80 && !isSeenAgain($0) && !goneBefore.contains($0) }), let name = visits[v].seen.first(where: { isOnly($0.key, v) })?.key {
            planted = slips[10]; expected = name
            report = try deleter(byApp).delete(from: screen.date(start + 120), to: .distantFuture)
        } else if slip == 11, isLate, isSure, let v = open, visits[v].changed < start, !isSeenAgain(v), let name = visits[v].seen.first(where: { isOnly($0.key, v) })?.key {
            planted = slips[11]; expected = name
            report = try deleter(false).deleteLast(minutes: minutes, now: screen.date(t))
        } else {
            report = try deleter(byApp).deleteLast(minutes: minutes, now: screen.date(t))
        }
        says = report.records.mayHaveKeptOpenPage
        if slip == 12, isLate, isOpen, says, let v = open, mustSay == [v], !visits[v].isChat, visits[v].changed < start - 60, visits[v].seen.contains(where: { $0.value.state == .unsure && isOnly($0.key, v) }) { says = false; planted = slips[12]; expected = "nothing says so" }
        guard report.fileErrors.isEmpty, report.records.backupErrors.isEmpty else { throw Red(lines: ["the delete reports \(report.errorDetails)"]) }
        if !report.records.purged { add("not scrubbed at once") }
        add(byApp ? "deletes in the menu" : "deletes by command")
        if says { add("said a page may have stayed") }
        try plantAfterDelete(isLate)
        try check("after deleting \(minutes) minutes at \(Int(t)) s, \(byApp ? "menu" : "command")", purged: report.records.purged) { found in
            var bad: [String] = []
            for v in mustSay where !says {
                if let name = visits[v].seen.first(where: { $0.value.state == .unsure && isOnly($0.key, v) && found[$0.key] != nil })?.key { bad.append("\(name): its page was open when the time began and stayed, but nothing says so") }
            }
            for v in taken where visits[v].seen.contains(where: { isOnly($0.key, v) && found[$0.key] == nil }) { add(visits[v].isChat ? "earlier chat parts gone" : "similar pages gone") }
            return bad
        }
    }

    func isSeenAgain(_ v: Int) -> Bool { visits.indices.contains { $0 > v && visits[$0].key == visits[v].key } }

    func isOnly(_ name: String, _ v: Int) -> Bool { !visits.indices.contains { $0 != v && (visits[$0].seen[name].map { $0.state != .gone } ?? false) } }

    func plantAfterDelete(_ isLate: Bool) throws {
        guard isLate, [1, 2, 3, 4, 5, 6, 7, 8, 16, 17].contains(slip) else { return }
        func name(_ state: S, title: Bool = false) -> String? {
            let all = states()
            for v in visits.indices.reversed() {
                let names = windows[visits[v].window].names
                if let found = visits[v].seen.keys.sorted().first(where: { names.contains($0) == title && all[$0] == state }) { return found }
            }
            return nil
        }
        func plant(_ text: String, title: String = "page") throws {
            try database.moments.insert(Moment(timestamp: screen.date(t - 86_400 * 9), appName: "Notes", bundleID: "test.Notes", windowTitle: title, text: text, source: .accessibility))
        }
        let db = database.database
        switch slip {
        case 1, 2, 16:
            guard let name = name(.here) else { return }
            expected = name
            for var m in try database.moments.moments(from: .distantPast, to: .distantFuture) where m.text.contains(name) {
                if slip == 1 { try database.inTransaction { try db.execute("DELETE FROM moments WHERE id = '\(m.id.uuidString)'") }; continue }
                m.text = slip == 2 ? m.text.split(separator: "\n").filter { !$0.contains(name) }.joined(separator: "\n") : m.text.replacingOccurrences(of: line[name]!, with: line[name]! + "s")
                _ = try database.moments.update(m, replacing: nil)
            }
        case 3:
            guard let pin = pins.last(where: { $0.state == .here }) else { return }
            expected = pin.token
            try database.inTransaction { try db.execute("DELETE FROM pins WHERE note LIKE '\(pin.token)%'") }
        case 4:
            guard let name = name(.gone) else { return }
            expected = name; try plant(line[name]!)
        case 5:
            guard let name = name(.gone, title: true) else { return }
            expected = name; try plant("nothing", title: "\(name) page")
        case 6:
            guard let name = name(.gone) else { return }
            expected = name
            try db.execute("PRAGMA secure_delete = OFF")
            try db.execute("CREATE TABLE left_over (t TEXT); INSERT INTO left_over VALUES ('\(line[name]!)'); DELETE FROM left_over; DROP TABLE left_over")
        case 7:
            guard let name = name(.gone) else { return }
            expected = name
            try db.execute("INSERT INTO \(Schema.searchIndexes.first { $0.hasPrefix("transcripts") }!)(rowid, text) VALUES (999999999, '\(name)')")
        case 17:
            expected = "in a fresh connection"
            try db.execute("UPDATE moments_fts_data SET block = zeroblob(length(block)) WHERE id = (SELECT max(id) FROM moments_fts_data)")
        case 8:
            guard let pin = pins.last(where: { $0.state == .gone }) else { return }
            expected = pin.token
            try database.pins.insert(Pin(time: screen.date(t - 86_400), app: "Notes", title: "page", note: "\(pin.token) pinned"))
        default: return
        }
        planted = slips[slip]
    }

    func states() -> [String: S] {
        var all: [String: S] = [:]
        func note(_ name: String, _ s: S) {
            switch (all[name], s) {
            case (.here, _): break
            case (_, .here): all[name] = .here
            case (.unsure, _): break
            default: all[name] = s
            }
        }
        for v in visits { for (name, s) in v.seen { note(name, s.state) } }
        for p in pins { note(p.token, p.state) }
        for name in forbidden { all[name] = .gone }
        return all
    }

    static func tokens(in text: Data) -> Set<String> {
        var out = Set<String>()
        text.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var i = 0
            while i + 9 <= p.count {
                if p[i] == 0x7A, p[i + 1] == 0x77, p[i + 8] == 0x78, p[(i + 2)..<(i + 8)].allSatisfy({ $0 >= 0x62 && $0 <= 0x6D }) {
                    out.insert(String(decoding: p[i..<(i + 9)], as: UTF8.self)); i += 9
                } else { i += 1 }
            }
        }
        return out
    }

    func story() -> String {
        var out = ["deletes: \(history.suffix(8).joined(separator: ", "))"]
        for v in visits.indices.suffix(16) {
            let x = visits[v], all = x.seen.values
            func n(_ s: S) -> Int { all.filter { $0.state == s }.count }
            out.append("visit \(v) window \(x.window) \(windows[x.window].kind) \(windows[x.window].names[0]) \(Int(x.start))-\(Int(x.leave)) then \(x.after.rawValue), run \(x.session), \(n(.here)) here \(n(.gone)) gone \(n(.unsure)) unsure")
        }
        for p in pins.suffix(5) { out.append("pin \(p.token) at \(Int(p.time)) in visit \(p.visit): \(p.state)") }
        for b in breaks.suffix(5) { out.append("break \(b.why.rawValue) \(Int(b.from))-\(Int(b.to))") }
        out += ((try? column("SELECT rowid || ' ' || CAST(timestamp - \(screen.base) AS INTEGER) || ' changed ' || coalesce(CAST(updated_at - \(screen.base) AS INTEGER), '-') || ' ' || window_title FROM moments ORDER BY rowid DESC LIMIT 12")) ?? []).map { "row \($0)" }
        out += ((try? column("SELECT CAST(time - \(screen.base) AS INTEGER) || ' ' || title || ' ' || note FROM pins ORDER BY time DESC LIMIT 5")) ?? []).map { "pin row \($0)" }
        return out.joined(separator: "\n        ")
    }

    func column(_ sql: String, in other: RecallDatabase? = nil) throws -> [String] {
        let s = try (other ?? database).database.prepare(sql)
        var all: [String] = []
        while try s.step() { all.append(s.string(at: 0) ?? "") }
        return all
    }

    func check(_ when: String, purged: Bool, more: ([String: Int]) -> [String] = { _ in [] }) throws {
        var bad: [String] = [], found: [String: Int] = [:]
        let open = try column("PRAGMA integrity_check").joined(separator: " | ")
        let new = try RecallDatabase(databaseURL: folder.appendingPathComponent(RecallDatabase.fileName), keyStore: keys)
        var says: [String] = []
        do { says = try column("PRAGMA integrity_check", in: new).filter { $0 != "ok" } } catch { says = ["\(error)"] }
        for index in Schema.searchIndexes {
            do { try new.database.execute("INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)") } catch { says.append("\(index): \(error)") }
        }
        if !says.isEmpty { bad.append("the database fails SQLite's check in a fresh connection: \(says.joined(separator: " | "))") }
        if !bad.isEmpty { throw Red(lines: ["\(when), 1 wrong, the last delete \(about)"] + bad) }
        if open != "ok" {
            add("times the open connection saw an old index, fresh one \(says.isEmpty ? "ok" : "not ok"): \(open)")
            _ = try database.moments.search("paper")
            _ = try database.transcripts.search("paper")
            let again = try column("PRAGMA integrity_check").joined(separator: " | ")
            if again != "ok" { bad.append("the open connection still fails SQLite's check after a search: \(again)") } else { add("times it was ok after a search") }
        }
        let bodies = try column("""
            SELECT m.text || char(10) || coalesce((SELECT group_concat(b.text, char(10)) FROM moment_blocks AS l JOIN text_blocks AS b ON b.id = l.block_id WHERE l.moment_rowid = m.rowid), '') FROM moments AS m
            """)
        for body in bodies {
            for text in body.split(separator: "\n") {
                for name in Self.tokens(in: Data(text.utf8)) {
                    found[name, default: 0] += 1
                    if let whole = line[name], whole != text { bad.append("\(name): the line isn't exactly the same") }
                }
            }
        }
        for text in try column("SELECT window_title || ' ' || coalesce(url, '') FROM moments UNION ALL SELECT note || ' ' || title || ' ' || coalesce(url, '') FROM pins") { for name in Self.tokens(in: Data(text.utf8)) { found[name, default: 0] += 1 } }
        let all = states()
        for (name, state) in all {
            switch state {
            case .here: if found[name] == nil { bad.append("\(name): it should have stayed and is gone\(why(name))") }
            case .gone: if found[name] != nil { bad.append("\(name): it should be gone and is still here\(why(name))") }
            case .unsure: add("words that may go either way")
            }
        }
        for name in found.keys where all[name] == nil { bad.append("\(name): nobody knows this word") }
        bad += more(found)
        for v in visits.indices { for (name, s) in visits[v].seen where s.state == .unsure && (found[name] == nil || isOnly(name, v)) { visits[v].seen[name]!.state = found[name] == nil ? .gone : .here } }
        for n in pins.indices where pins[n].state == .unsure { pins[n].state = found[pins[n].token] == nil ? .gone : .here }
        for (name, _) in all.filter({ $0.value == .here }).shuffled(using: &r).prefix(12) where line[name] != nil {
            if try database.moments.search(name).isEmpty { bad.append("\(name): search doesn't find it") }
        }
        add("checks")
        if !bad.isEmpty { throw Red(lines: ["\(when), \(bad.count) wrong, the last delete \(about)"] + bad.sorted()) }
    }

    func why(_ name: String) -> String {
        let all = visits.indices.filter { visits[$0].seen[name] != nil }
        guard !all.isEmpty else { return pins.last { $0.token == name }.map { " (a pin at \(Int($0.time)) in visit \($0.visit))" } ?? (forbidden.contains(name) ? " (never recorded)" : "") }
        return " (\(windows[visits[all[0]].window].kind)" + all.suffix(6).map { v in
            let s = visits[v].seen[name]!, x = visits[v]
            return ", visit \(v) \(s.state) from \(Int(x.start)) to \(Int(x.leave)), in view \(Int(s.first)) to \(Int(s.last)), then \(x.after.rawValue)"
        }.joined() + ")"
    }

    func writeRows(to place: URL) throws {
        var rows = try database.moments.moments(from: .distantPast, to: .distantFuture).map { m in
            ["at": m.timestamp.timeIntervalSince1970, "until": m.updatedAt?.timeIntervalSince1970 ?? 0, "app": m.appName, "title": m.windowTitle, "url": m.url ?? "", "text": m.text] as [String: Any]
        }
        rows += try column("SELECT time || ' ' || title || ' ' || coalesce(url, '') || ' ' || note FROM pins ORDER BY time, note").map { ["pin": $0] }
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) }.sorted()
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: place)
    }

    func plan(_ from: Double) {
        guard r.chance(0.10) else { return }
        let byApp = r.chance(0.8)
        let minutes = byApp ? [5, 5, 15, 15, 15, 60, 60, 1440].randomElement(using: &r)! : [5, 15, 60, 180, 1500, 4320].randomElement(using: &r)!
        guard minutes < 1440 || r.chance(0.5) else { return }
        planned.append((from + Double(minutes) * 60, minutes, byApp))
    }

    func run() async throws {
        for d in 0..<days {
            t = max(t + 60, Double(d) * day + 8 * 3600 + r.some(0.0...3600.0).rounded())
            var near: [Int] = (0..<4).map { _ in newWindow() }
            let end = Double(d) * day + 8 * 3600 + r.some(3.0...10.0) * 3600
            while t < end {
                let u = r.some(0.0...1.0), length = pow(10, r.some(1.0...3.2)).rounded()
                if u < 0.74 {
                    if near.count > 8 { near.removeFirst() }
                    if r.chance(0.3) { near.append(newWindow()) }
                    let w = r.chance(0.35) ? visits.last?.window ?? near[0] : near.randomElement(using: &r)!
                    if windows[w].kind == .invoice, r.chance(0.6) {
                        let n = r.chance(0.8) ? 1 : windows[w].lines.count / 2
                        for _ in 0..<n { windows[w].lines[r.some(0...(windows[w].lines.count - 1))] = newLine() }
                    } else if windows[w].kind == .terminal, r.chance(0.5) { windows[w].lines = (0..<r.some(3...30)).map { _ in newLine() } }
                    plan(t + r.some(0.0...length))
                    try await stay(w, for: length)
                } else {
                    let v = r.some(0.0...1.0), short = min(length, 900)
                    plan(t + r.some(0.0...short))
                    if v < 0.25 { try await hidden(.pause, for: short) } else if v < 0.5 { try await hidden(.away, for: length) } else if v < 0.7 { try await hidden(.unrecorded, for: short) }
                    else if v < 0.8 { try await hidden(.own, for: min(short, 120)) } else if v < 0.9 { try await hidden(.blind, for: min(short, 200)) } else { try await restart(crash: r.chance(0.3)) }
                }
            }
            try await hidden(.away, for: 60)
            try check("at the end of day \(d)", purged: false)
        }
    }
}

func minutes(_ root: URL, seed: Int, days: Int, slip: Int) async -> (line: String, code: Int32) {
    let began = Date()
    func numbers(_ m: Minutes) -> String { m.count.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ") }
    do {
        let m = try Minutes(root, seed: seed, days: days, slip: slip)
        var red: [String] = []
        do { try await m.run() } catch let e as Red { red = e.lines }
        if slip > 0 {
            if m.planted.isEmpty { return ("NOT PLANTED \(slip) \(slips[slip])\(red.isEmpty ? "" : ", red before: \(red.prefix(3).joined(separator: " | "))")", 4) }
            let isFound = red.contains { $0.contains(m.expected) }
            try? FileManager.default.removeItem(at: m.folder)
            return ("\(isFound ? "ok    " : "WRONG ") \(slip) \(slips[slip]): \(red.first { $0.contains(m.expected) } ?? (red.isEmpty ? "nothing was red" : red.prefix(3).joined(separator: " | ")))", isFound ? 0 : 3)
        }
        if !red.isEmpty { return ("RED seed \(seed): \(red.prefix(7).joined(separator: "\n    "))\n    \(numbers(m))\n        \(m.story())", 3) }
        if let place = ProcessInfo.processInfo.environment["MINUTES_ROWS"] { try m.writeRows(to: URL(fileURLWithPath: place).appendingPathComponent("minutes-\(seed).jsonl")) }
        let deletes = m.count["deletes in the menu", default: 0] + m.count["deletes by command", default: 0]
        try? FileManager.default.removeItem(at: m.folder)
        if deletes < days * 2 || m.count["visits", default: 0] < days * 20 { return ("SHORT seed \(seed): did too little, \(numbers(m))", 5) }
        return ("green seed \(seed), \(Int(Date().timeIntervalSince(began))) s: \(numbers(m))", 0)
    } catch { return ("RED seed \(seed): the test itself failed: \(error)", 4) }
}
