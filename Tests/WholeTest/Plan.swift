import Foundation

let day = 86_400.0

struct RNG: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
    mutating func some(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &self) }
    mutating func some(_ r: ClosedRange<Int>) -> Int { Int.random(in: r, using: &self) }
}

enum Kind: String { case page, sound, video, pin }

struct Item {
    var id: Int
    var kind: Kind
    var start: Double
    var end: Double
    var grown: Double?
    var bytes: Int
    var word: String { Item.word(id, "a") }
    var laterWord: String { Item.word(id, "b") }
    static func word(_ n: Int, _ last: String) -> String {
        let letters = Array("bcdfghjklm")
        return "zq" + String(format: "%06d", n).map { String(letters[Int(String($0))!]) }.joined() + last + "x"
    }
    var data: Data {
        var r = RNG(s: UInt64(id) &* 7919 &+ 3)
        if bytes > 200_000 {
            var block = Data()
            while block.count < 65_536 { withUnsafeBytes(of: r.next()) { block.append(contentsOf: $0) } }
            var d = Data(capacity: bytes + 65_536)
            while d.count < bytes { d.append(block) }
            return d.prefix(bytes)
        }
        var d = Data(capacity: bytes + 8)
        while d.count < bytes { withUnsafeBytes(of: r.next()) { d.append(contentsOf: $0) } }
        return d.prefix(bytes)
    }
    func overlaps(_ from: Double, _ to: Double) -> Bool {
        switch kind {
        case .page: start < to && max(start, grown ?? start) >= from
        case .pin: start >= from && start < to
        case .sound, .video: start < to && end > from
        }
    }
}

enum Act {
    case save(Int), grow(Int), restart, delete(Double, Double?), cleanup, turnOn, turnOff
    case backup, round, sendDeletions, restore, settle, end
    var name: String { String(describing: self).split(separator: "(")[0].description }
}

enum Trouble { case none, kill(Int, torn: Bool), full(Int, Int) }

struct Event { var at: Double; var act: Act; var trouble = Trouble.none }

struct Settings {
    var videoDays = 14, audioDays = 30, textDays = 60
    var limit: Int64?
    var fits = false
    var backup: Bool
}

struct Plan {
    var items: [Item] = []
    var events: [Event] = []
    var settings: Settings
    let harsh: Bool
    var changedAt = Double.infinity
    var changed: Settings

    func settings(at t: Double) -> Settings { t < changedAt ? settings : changed }

    init(seed: Int, days: Int) {
        var r = RNG(s: UInt64(seed) &* 1_000_003 &+ 17)
        harsh = seed % 2 == 0
        let which = (seed / 2) % 3
        settings = Settings(limit: which == 2 ? ProcessInfo.processInfo.environment["WHOLE_LIMIT"].map { Int64($0)! } ?? 6_000_000 : nil, backup: which == 0 || (which == 2 && seed % 4 < 2))
        let isBig = (41...44).contains(seed)
        if isBig { settings.limit = 200_000_000_000; settings.fits = true; settings.backup = false }
        changed = settings
        changedAt = Double(days / 2) * day
        let shorter = r.chance(0.5)
        changed.videoDays = shorter ? 7 : 21
        changed.audioDays = shorter ? 20 : 40
        changed.textDays = shorter ? 45 : 75
        let risk = harsh ? 0.10 : 0.01
        let isSmall = ProcessInfo.processInfo.environment["WHOLE_DISK"] != nil || ProcessInfo.processInfo.environment["WHOLE_NO_RESTORE"] != nil
        if isSmall { settings.backup = false; changed.backup = false }
        var isOn = false
        func trouble(_ most: Int, _ r: inout RNG) -> Trouble {
            guard r.chance(risk) else { return .none }
            let n = Int(pow(Double(most), r.some(0.0...1.0)))
            return r.chance(0.6) ? .kill(n, torn: r.chance(0.4)) : .full(n, r.some(1...12))
        }
        func add(_ at: Double, _ act: Act, _ t: Trouble = .none) { events.append(Event(at: at, act: act, trouble: t)) }
        func save(_ t: Double, _ r: inout RNG, certain: Bool = false) -> Double {
            let u = r.some(0.0...1.0), id = items.count
            let kind: Kind = u < 0.45 ? .page : u < 0.70 ? .sound : u < 0.93 ? .video : .pin
            var item = Item(id: id, kind: kind, start: t + 0.5, end: t + 1, bytes: 0)
            var grows = false
            var also: (id: Int, end: Double)?
            switch kind {
            case .page: grows = r.chance(0.4)
            case .sound: item.end = t + 0.5 + r.some(20.0...280.0); item.bytes = r.some(2_000...8_000)
            case .video: item.end = t + 300.5; item.bytes = r.some(20_000...70_000) * (isBig ? 400 : 1)
            case .pin: break
            }
            if grows { item.grown = t + r.some(60.0...540.0) }
            items.append(item)
            if [.page, .video].contains(kind), !certain, r.chance(0.35) {
                let length = r.some(20.0...240.0), from = item.end - r.some(1.0...min(60.0, item.end - item.start + 4))
                items.append(Item(id: items.count, kind: .sound, start: from, end: from + length, bytes: r.some(2_000...8_000)))
                also = (items.count - 1, from + length)
            }
            add(item.end + 1, .save(id), certain ? .none : trouble(40, &r))
            if let grown = item.grown { add(grown, .grow(id), certain ? .none : trouble(30, &r)); if let also { add(max(grown, also.end) + 2, .save(also.id), trouble(40, &r)); return max(grown, also.end) + 6 }; return grown + 5 }
            if let also { add(max(item.end, also.end) + 2, .save(also.id), trouble(40, &r)); return max(item.end, also.end) + 6 }
            return item.end + 5
        }
        var d = 0, restores = [days / 3, days * 2 / 3], sinceRestart = 0
        if settings.backup { add(9 * 3600, .turnOn); isOn = true }
        while d < days {
            let midnight = Double(d) * day
            var t = midnight + 8 * 3600 + r.some(0.0...5400.0)
            let saves = r.some(16...26), cleanAt = r.some(3...(saves - 3))
            let deleteAt = r.chance(0.42) ? r.some(2...(saves - 1)) : -1
            for n in 0..<saves {
                t = save(t, &r) + (r.chance(0.12) ? r.some(3600.0...7200.0) : r.some(30.0...2200.0))
                if t > midnight + day + (n % 2 == 0 ? 3600 : -5400) { break }
                if n == deleteAt {
                    let u = r.some(0.0...1.0)
                    let from = u < 0.2 ? 300.0 : u < 0.4 ? 900 : u < 0.65 ? 3600 : u < 0.8 ? 86_400 : 0
                    if from > 0 { add(t, .delete(t - from, nil), trouble(300, &r)) }
                    else { let a = t - r.some(7_000.0...30_000.0); add(t, .delete(a, a + r.some(600.0...6000.0)), trouble(300, &r)) }
                    t += 20
                    if isOn { add(t, .sendDeletions); add(t + 5, .round); t += 60 }
                }
                if n == cleanAt { add(t, .cleanup, trouble(400, &r)); t += 60 }
                if isOn, r.chance(0.12) { add(t, .round, trouble(200, &r)); t += 60 }
            }
            if isOn { add(t, .backup, trouble(400, &r)); add(t + 60, .round); t += 120 }
            sinceRestart += 1
            if r.chance(0.35) || sinceRestart > 3 { add(t, .restart, harsh && r.chance(0.4) ? .kill(r.some(1...25), torn: false) : .none); sinceRestart = 0; t += 60 }
            if let next = restores.first, d >= next {
                restores.removeFirst()
                guard !isSmall, !isBig else { d += 1; continue }
                if !isOn { add(t, .turnOn); isOn = true; t += 60 }
                if !settings.backup || r.chance(0.5) {
                    add(t, .cleanup); t += 60
                    add(t, .backup); add(t + 30, .round); t += 120
                }
                if r.chance(0.6) {
                    for _ in 0..<r.some(1...3) { t = save(t, &r, certain: true) + 30 }
                    if r.chance(0.6) { add(t, .delete(t - 40_000, t - 5_000)); add(t + 10, .sendDeletions); t += 60 }
                }
                t += 60
                add(t, .restore, harsh && r.chance(0.5) ? .kill(Int(pow(600, r.some(0.0...1.0))), torn: false) : .none)
                t += 300
                add(t, .turnOn); add(t + 30, .backup); add(t + 60, .round); add(t + 90, .settle); t += 200
                if !settings.backup { add(t, .turnOff); isOn = false; t += 60 }
            }
            d += r.chance(0.05) ? r.some(2...5) : 1
        }
        let last = max(events.last!.at + 3600, Double(days) * day)
        add(last, .restart); add(last + 1200, .cleanup); add(last + 1300, .end)
        let order = events.indices.sorted { (events[$0].at, $0) < (events[$1].at, $1) }
        events = order.map { events[$0] }
        if settings.backup, let on = events.firstIndex(where: { if case .turnOn = $0.act { true } else { false } }) {
            events = events.enumerated().filter { n, e in if n < on, case .round = e.act { false } else { true } }.map(\.element)
        }
        for n in 1..<events.count where events[n].at <= events[n - 1].at { events[n].at = events[n - 1].at + 0.25 }
        if let back = ProcessInfo.processInfo.environment["WHOLE_DELETE_BACK"].flatMap({ Double($0) }),
           let wait = Optional(ProcessInfo.processInfo.environment["WHOLE_DELETE_WAIT"].flatMap { Double($0) } ?? 3),
           let n = events.firstIndex(where: { e in if case .delete = e.act { e.at > (back + wait) * day } else { false } }) {
            events[n].act = .delete((back - 3) * day, nil)
        }
    }
}
