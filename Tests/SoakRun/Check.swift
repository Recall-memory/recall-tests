import CoreGraphics
import Foundation
import RecallCore

@testable import RecallAudio
@testable import RecallKit
@testable import RecallScreen
@testable import RecallStorage

struct Losses {
    static let stops: Set<String> = ["paused", "locked", "asleep", "quit", "late-quit", "kill"]
    static let reach: [String: [String: Double]] = [
        "kill": ["text": 35, "picture": 325, "mic": 35, "system": 35],
        "paused": ["picture": 325, "mic": 63, "system": 63],
        "locked": ["text": 1, "picture": 0.5],
        "asleep": ["text": 1, "picture": 0.5],
        "late-quit": ["text": 1, "picture": 0.5],
    ]
    let kind: String
    var all = 0
    var skipped = 0
    var allowed: [String: (count: Int, longest: Double)] = [:]
    var lost: [String: Int] = [:]
    var examples: [String] = []
    var times: [Double] = []
    var red: Int { lost.values.reduce(0, +) }

    init(_ kind: String, _ entries: [Entry], _ edges: [Entry], still: (Double, Double) -> Double, kept: (Entry) -> Bool) {
        self.kind = kind
        let sound = kind == "mic" || kind == "system"
        let answers = entries.map(kept)
        var nextKept = [Double](repeating: .infinity, count: entries.count + 1)
        var runEnd = [Double](repeating: 0, count: entries.count + 1)
        for index in entries.indices.reversed() {
            nextKept[index] = answers[index] ? entries[index].at : nextKept[index + 1]
            let joined = index + 1 < entries.count && entries[index + 1].at - entries[index].at < 4
            runEnd[index] = joined ? runEnd[index + 1] : entries[index].at
        }
        for (index, entry) in entries.enumerated() {
            if answers[index] {
                all += 1
                continue
            }
            if let last = edges.last(where: { $0.at <= entry.at }), Self.stops.contains(last.name) {
                skipped += 1
                continue
            }
            let stop = edges.first { $0.at > entry.at && Self.stops.contains($0.name) }
            let left = stop.map { $0.at - entry.at } ?? .infinity
            if let stop, sound, ["locked", "paused"].contains(stop.name), left <= 1.3 {
                skipped += 1
                continue
            }
            all += 1
            let killed = stop.map { stop in
                (["locked", "asleep"].contains(stop.name) || (stop.name == "paused" && kind == "text"))
                    && edges.contains { $0.name == "kill" && $0.at >= stop.at && $0.at - stop.at <= 5 }
            } ?? false
            let rule = killed ? "kill" : stop?.name ?? ""
            if let stop, let limit = Self.reach[rule]?[kind], nextKept[index] > stop.at,
                left <= limit + (kind == "picture" ? still(entry.at, stop.at) : 0),
                !(sound && rule == "kill") || (stop.at - runEnd[index] <= 6 && lastRun(entries, from: index, to: stop.at, runEnd))
            {
                let name = killed ? "\(stop.name) and kill" : stop.name
                let before = allowed[name] ?? (0, 0)
                allowed[name] = (before.count + 1, max(before.longest, left))
                continue
            }
            let place: String
            if let stop, let limit = [1.0, 3, 10, 30, 300].first(where: { left <= $0 }) {
                place = "\(Int(limit)) s or less before \(stop.name)"
            } else if let last = edges.last(where: { $0.at <= entry.at }), entry.at - last.at <= 5 {
                place = "5 s or less after \(last.name)"
            } else {
                place = "in the middle"
            }
            lost[place, default: 0] += 1
            times.append(entry.at)
            if examples.count < 12 { examples.append("\(entry.name) \(entry.at) step \(entry.step), \(place)") }
        }
    }

    private func lastRun(_ entries: [Entry], from index: Int, to stop: Double, _ runEnd: [Double]) -> Bool {
        let after = entries[index...].first { $0.at > runEnd[index] }
        return after.map { $0.at >= stop } ?? true
    }

    func show() {
        for (name, part) in allowed.sorted(by: { $0.key < $1.key }) {
            say("ALLOWED \(kind) \(part.count) before \(name), up to \(f(part.longest)) s")
        }
        say("LOST \(kind) \(red) of \(all), skipped at an edge \(skipped) " + lost.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "))
        for example in examples { say("  \(kind) \(example)") }
    }
}

struct Check {
    let work: URL
    let day: Day
    var folder: URL { work.appendingPathComponent("data") }

    private func rows(_ database: RecallDatabase, _ sql: String, _ columns: Int) throws -> [[String]] {
        let store = database.database
        return try store.locked {
            let statement = try store.prepare(sql)
            var found: [[String]] = []
            while try statement.step() { found.append((0..<columns).map { statement.string(at: Int32($0)) ?? "" }) }
            return found
        }
    }

    private func grey(_ image: CGImage) -> [Int] {
        var pixels = [UInt8](repeating: 0, count: 96 * 62)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(
                data: bytes.baseAddress, width: 96, height: 62, bitsPerComponent: 8, bytesPerRow: 96,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 62))
        }
        return pixels.map(Int.init)
    }

    private func apart(_ one: [Int], _ other: [Int]) -> Double {
        Double(zip(one, other).reduce(0) { $0 + abs($1.0 - $1.1) }) / Double(max(1, one.count))
    }

    private func drawn(_ at: Double) -> [Int]? {
        let screen = SyntheticScreen(width: 2_056, height: 1_328)
        return screen.frame(at: at - day.start.timeIntervalSince1970, start: day.start)
            .flatMap(ScreenFeed.image(of:)).map(grey)
    }

    private func likeness(_ one: [Double], _ other: [Double]) -> Double? {
        let count = Double(one.count)
        let first = one.reduce(0, +) / count
        let second = other.reduce(0, +) / count
        var both = 0.0
        var left = 0.0
        var right = 0.0
        for (a, b) in zip(one, other) {
            both += (a - first) * (b - second)
            left += (a - first) * (a - first)
            right += (b - second) * (b - second)
        }
        return left > 0 && right > 0 ? both / (left * right).squareRoot() : nil
    }

    private func still(_ from: Double, _ to: Double) -> Double {
        var seconds = 0.0
        var at = from
        while at < to {
            if day.now(Date(timeIntervalSince1970: at)).phase == .quiet { seconds += 1 }
            at += 1
        }
        return seconds
    }

    private func gaps(_ entries: [Entry], _ edges: [Entry], until end: Double) -> Int {
        var times: [String: [Double]] = [:]
        for entry in entries where entry.kind != "edge" {
            let kind = entry.kind == "sound" ? entry.name : entry.kind == "look" ? "text" : entry.kind
            times[kind, default: []].append(entry.at)
        }
        func quiet(_ kind: String, _ at: Double, _ reach: Double) -> Bool {
            let list = times[kind] ?? []
            var low = 0
            var high = list.count
            while low < high {
                let middle = (low + high) / 2
                if list[middle] < at - reach { low = middle + 1 } else { high = middle }
            }
            return low == list.count || list[low] > at + 0.6
        }
        var found: [String: Int] = [:]
        var first: [String: Double] = [:]
        var slowest: [String: Double] = [:]
        for (index, edge) in edges.enumerated() where !Losses.stops.contains(edge.name) {
            let close = index + 1 < edges.count ? edges[index + 1].at : end
            if index == 0 || Losses.stops.contains(edges[index - 1].name), day.recordsScreen(Date(timeIntervalSince1970: edge.at)) {
                for kind in ["picture", "text"] {
                    if let next = times[kind]?.first(where: { $0 >= edge.at }), next < close {
                        slowest[kind] = max(slowest[kind] ?? 0, next - edge.at)
                    }
                }
            }
            var at = edge.at + 15
            while at < close - 1 {
                defer { at += 1 }
                let now = Date(timeIntervalSince1970: at)
                let state = day.now(now)
                guard [.busy, .meeting].contains(state.phase), state.since > 15 else { continue }
                var missing: [String] = []
                if quiet("picture", at, 6) { missing.append("picture") }
                if quiet("text", at, 25) { missing.append("text") }
                for stream in ["mic", "system"] where (0...4).allSatisfy({ day.talks(stream, now.addingTimeInterval(-Double($0))) }) {
                    if quiet(stream, at, 4) { missing.append(stream) }
                }
                for kind in missing {
                    found[kind, default: 0] += 1
                    if first[kind] == nil { first[kind] = at }
                }
            }
        }
        say("SLOWEST START " + slowest.sorted { $0.key < $1.key }.map { "\($0.key) \(f($0.value)) s" }.joined(separator: ", "))
        for (kind, seconds) in found.sorted(by: { $0.key < $1.key }) {
            say("  NOT ASKED FOR \(kind) for \(seconds) s while it should record, first at \(first[kind] ?? 0)")
        }
        return found.values.reduce(0, +)
    }

    func run(last: Bool, quick: Bool = false) async throws {
        let keys = FileKeys(work)
        let database = try RecallDatabase.open(in: folder, keyStore: keys)
        let media = LazyMediaFiles(dataDirectory: folder, keyStore: keys)
        let entries = try Ledger.read(work)
        let edges = entries.filter { $0.kind == "edge" }
        var reds: [String: Int] = [:]
        var seen: Set<String> = []
        func red(_ name: String, _ count: Int) { if count > 0 { reds[name, default: 0] += count } }

        var kinds: [String: Int] = [:]
        var before: [String: Int] = [:]
        for edge in edges {
            kinds[edge.name, default: 0] += 1
            if ["quit", "kill"].contains(edge.name) {
                before["\(edge.name) in \(day.now(Date(timeIntervalSince1970: edge.at)).phase.rawValue)", default: 0] += 1
            }
        }
        say("CHECK entries \(entries.count) edges " + (kinds.map { "\($0.key)=\($0.value)" } + before.map { "\($0.key)=\($0.value)" }).sorted().joined(separator: "; "))
        let waiting = PendingMediaRows.count(in: MediaFolder(dataDirectory: folder))
        let judges = last || waiting == 0
        if waiting > 0 { say("ROWS WAITING TO BE SAVED \(waiting)") }

        var marks: Set<String> = []
        for row in try rows(database, "SELECT text FROM moment_texts", 1) {
            for word in row[0].split(whereSeparator: { !$0.isLetter }) where word.count == 10 && word.hasPrefix("zq") && word.hasSuffix("ax") {
                marks.insert(String(word))
            }
        }
        seen.formUnion(marks)
        let texts = Losses("text", entries.filter { $0.kind == "text" }, edges, still: still) { marks.contains($0.name) }
        texts.show()
        red("text", texts.red)

        let videos = try rows(database, "SELECT id, file, started_at, ended_at FROM video_segments ORDER BY started_at", 4)
        var frames: [(id: Int64, at: Double, video: String)] = []
        for row in try rows(database, "SELECT id, captured_at, video_segment_id FROM frames ORDER BY captured_at", 3) {
            frames.append((Int64(row[0]) ?? 0, Double(row[1]) ?? 0, row[2]))
        }
        let filmed = videos.map { (from: Double($0[2]) ?? 0, to: Double($0[3]) ?? 0, id: $0[0]) }
        let shown = entries.filter { $0.kind == "picture" }
        let pictures = Losses("picture", shown, edges, still: still) { entry in
            filmed.contains { $0.from - 0.05 <= entry.at && entry.at <= $0.to + 0.05 }
        }
        if judges {
            pictures.show()
            red("picture", pictures.red)
        }
        let full = Set(frames.map(\.video))
        for video in videos {
            seen.insert("video \(video[0]) \(video[1])")
            if !full.contains(video[0]) {
                red("picture", 1)
                say("  VIDEO WITHOUT PICTURES \(video[0])")
            }
        }
        let reader = FrameReader(database: database, files: try media.store(), cache: DecryptedSegmentCache())
        var opened: Set<String> = []
        var compared = 0
        var wrong = 0
        var worst = 0.0
        var least = Double.infinity
        var ratio = 0.0
        var known: (id: Int64, picture: [Int])?
        let every = last && !quick ? max(5, shown.count / 400) : 25
        for (index, entry) in shown.enumerated() {
            let ending = index + 1 == shown.count || shown[index + 1].at - entry.at > 5
            guard index % every == 0 || (ending && !quick),
                let video = filmed.first(where: { $0.from - 0.05 <= entry.at && entry.at <= $0.to + 0.05 }),
                let frame = frames.last(where: { $0.video == video.id && $0.at <= entry.at + 0.05 })
            else { continue }
            do {
                if known?.id != frame.id {
                    guard let record = try database.video.frame(id: frame.id) else { throw CocoaError(.fileNoSuchFile) }
                    known = (frame.id, grey(try await reader.image(of: record)))
                }
                opened.insert(video.id)
                compared += 1
                guard let kept = known?.picture, let later = drawn(entry.at + 30) else { continue }
                let near = shown[max(0, index - 3)...index].compactMap { drawn($0.at) }.map { apart(kept, $0) }.min() ?? 255
                let far = apart(kept, later)
                worst = max(worst, near)
                least = min(least, far)
                if far > 3 { ratio = max(ratio, near / far) }
                if near > 8 || (far > 3 && near * 2 >= far) {
                    wrong += 1
                    if wrong <= 8 { say("  PICTURE \(frame.id) for \(entry.at) is apart by \(f(near, 2)), from the one 30 s later by \(f(far, 2))") }
                }
            } catch {
                wrong += 1
                if wrong <= 8 { say("  PICTURE \(frame.id) DOES NOT OPEN \(error)") }
            }
        }
        for video in videos where !opened.contains(video[0]) && full.contains(video[0]) {
            do {
                guard let id = frames.first(where: { $0.video == video[0] })?.id, let record = try database.video.frame(id: id)
                else { throw CocoaError(.fileNoSuchFile) }
                _ = try await reader.image(of: record)
            } catch {
                wrong += 1
                say("  VIDEO \(video[0]) DOES NOT OPEN \(error)")
            }
        }
        red("picturefile", wrong)
        say("PICTURES videos \(videos.count) longest \(f(filmed.map { $0.to - $0.from }.max() ?? 0)) s compared \(compared) wrong \(wrong), largest difference \(f(worst, 2)), smallest to 30 s later \(f(least, 2)), worst share \(f(ratio, 2))")

        let clips = try database.audioSegments.segments(from: .distantPast, to: .distantFuture)
        let sounds = entries.filter { $0.kind == "sound" }
        var heard: [String: [(from: Double, to: Double)]] = [:]
        var broken = 0
        var alike = Double.infinity
        var short = 0
        let decoder = EncryptedAudioReader(mediaFiles: media)
        for clip in clips {
            seen.insert("sound \(clip.file)")
            let from = clip.startedAt.timeIntervalSince1970
            let to = clip.endedAt.timeIntervalSince1970
            heard[clip.stream.rawValue, default: []].append((from, to))
            do {
                let samples = try autoreleasepool { try decoder.samples(of: clip) }
                let seconds = Double(samples.count) / 16_000
                if abs(seconds - (to - from)) > 0.5 {
                    broken += 1
                    say("  SOUND \(clip.file) has \(f(seconds)) s, its row says \(f(to - from)) s")
                }
                var real: [Double] = []
                var kept: [Double] = []
                for piece in sounds where piece.name == clip.stream.rawValue && piece.at >= from && piece.at + 0.5 <= to {
                    let start = Int((piece.at - from) * 16_000)
                    guard start + 8_000 <= samples.count else { continue }
                    real.append(piece.value)
                    kept.append(loudness(samples[start..<(start + 8_000)]))
                }
                let level = kept.reduce(0, +) / max(0.000_001, real.reduce(0, +))
                let same = real.count >= 8 ? likeness(real, kept) ?? 0 : 1
                if real.count < 8 { short += 1 } else { alike = min(alike, same) }
                if same < 0.6 || (!real.isEmpty && !(0.5...2).contains(level)) {
                    broken += 1
                    say("  SOUND \(clip.file) isn't what was played, alike \(f(same, 2)), level \(f(level, 2))")
                }
            } catch {
                broken += 1
                say("  SOUND \(clip.file) DOES NOT OPEN \(error)")
            }
        }
        red("soundfile", broken)
        for stream in ["mic", "system"] {
            let kept = heard[stream] ?? []
            let losses = Losses(stream, sounds.filter { $0.name == stream }, edges, still: still) { entry in
                kept.contains { $0.from <= entry.at + 0.25 && entry.at + 0.25 <= $0.to }
            }
            if judges {
                losses.show()
                for time in losses.times.prefix(80) {
                    let before = kept.filter { $0.from <= time }.max { $0.to < $1.to }
                    let next = kept.filter { $0.from > time }.min { $0.from < $1.from }
                    let edge = edges.first { $0.at > time }
                    var line = "MISSING \(stream) \(time)"
                    if let before { line += " clip before \(f(before.to - before.from, 2)) s long, ends \(f(time - before.to, 2)) s before it" }
                    if let next { line += ", next clip \(f(next.from - time, 2)) s after it" }
                    if let edge { line += ", \(edge.name) \(f(edge.at - time, 1)) s after it" }
                    say(line)
                }
                red("sound", losses.red)
            }
        }
        let told = entries.filter { $0.kind == "told" }
        say("SLEEP TOLD at most \(f(told.map(\.value).max() ?? 0, 2)) s late")
        var unseen: [String] = []
        func after(_ kind: String, _ least: Double, _ kept: (Entry) -> Bool) {
            let late = entries.filter { $0.kind == "after-" + kind }
                .filter { entry in
                    let at = day.now(Date(timeIntervalSince1970: entry.at))
                    let late = told.first { at.phase == .asleep && $0.step == entry.step && abs($0.at - $0.value - entry.at + at.since) < 5 }
                    return at.since >= least + (late?.value ?? 0)
                }
            let found = late.filter(kept)
            say("AFTER A LOCK OR SLEEP \(kind) kept \(found.count) of \(late.count)")
            for entry in found.prefix(6) {
                say("  \(entry.name) \(f(day.now(Date(timeIntervalSince1970: entry.at)).since, 2)) s after it, step \(entry.step)")
            }
            red("after", found.count)
            if late.isEmpty { unseen.append("\(kind) after a lock or sleep") }
        }
        after("text", 0.3) { marks.contains($0.name) }
        after("picture", 0.3) { entry in frames.contains { abs($0.at - entry.at) < 0.05 } }
        after("sound", 1.2) { entry in (heard[entry.name] ?? []).contains { $0.from <= entry.at + 0.25 && entry.at + 0.25 <= $0.to } }
        let wordless = Int(
            try rows(
                database,
                "SELECT count(*) FROM audio_segments a WHERE NOT EXISTS (SELECT 1 FROM transcript_segments t WHERE t.audio_segment_id = a.id)", 1
            ).first?.first ?? ""
        ) ?? -1
        if last { red("words", abs(wordless)) }
        say("SOUNDS clips \(clips.count) wrong \(broken) least alike \(f(alike, 2)), too short to compare shape \(short), without text \(wordless)")

        red("notasked", gaps(entries, edges, until: entries.last?.at ?? 0))

        let list = work.appendingPathComponent("found.txt")
        let earlier = Set((try? String(contentsOf: list, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
        let gone = earlier.subtracting(seen)
        red("gone", gone.count)
        say("GONE \(gone.count) of \(earlier.count) found in an earlier check")
        for name in gone.sorted().prefix(12) { say("  GONE \(name)") }
        try earlier.union(seen).sorted().joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)

        let audit = Audit(database)
        let files = try audit.files(in: folder)
        red("missingfile", files.missing)
        say("FILES all \(files.all) without_row \(files.orphans) rows_without_file \(files.missing)")
        let whole = try audit.text("PRAGMA integrity_check")
        let foreign = try rows(database, "PRAGMA foreign_key_check", 1).count
        red("database", foreign + (whole == "ok" ? 0 : 1))
        say("INTEGRITY \(whole) foreign \(foreign)")
        if last {
            if waiting > 0 { red("rowswaiting", waiting) }
            var untested = ["paused", "locked", "asleep", "quit", "kill", "meeting"].filter { (kinds[$0] ?? 0) < 2 }
            for end in ["quit", "kill"] where (before["\(end) in busy"] ?? 0) + (before["\(end) in meeting"] ?? 0) == 0 {
                untested.append("\(end) while recording")
            }
            untested += unseen
            if kinds["late-quit"] == nil { untested.append("a quit before the main thread knew of the lock") }
            if marks.isEmpty || videos.isEmpty || heard["mic"] == nil || heard["system"] == nil { untested.append("a kind with nothing kept") }
            let whole = filmed.contains { one in
                one.to - one.from >= 299 && filmed.contains { $0.id != one.id && abs($0.from - one.to) <= 3 }
            }
            if !whole { untested.append("a video that closed after 5 minutes") }
            red("untested", untested.count)
            if !untested.isEmpty { say("NOT ENOUGH TESTED " + untested.joined(separator: ", ")) }
        }
        for (name, count) in reds.sorted(by: { $0.key < $1.key }) { say("RED \(name) \(count)") }
        say(reds.isEmpty ? "CHECK GREEN" : "CHECK RED")
        exit(reds.isEmpty ? 0 : reds.keys.elementsEqual(["untested"]) ? 4 : 1)
    }

    func plant(_ kind: String) throws {
        let database = try RecallDatabase.open(in: folder, keyStore: FileKeys(work))
        let clips = try database.audioSegments.segments(from: .distantPast, to: .distantFuture)
        let videos = try rows(database, "SELECT id, file FROM video_segments ORDER BY id", 2)
        let entries = try Ledger.read(work)
        func need<Value>(_ value: Value?) throws -> Value {
            guard let value else { throw CocoaError(.fileNoSuchFile) }
            return value
        }
        func delete(_ table: String, _ row: String) throws {
            _ = try rows(database, "DELETE FROM \(table) WHERE id = \(row)", 0)
        }
        func clip(before name: String, from least: Double, to most: Double) throws -> AudioSegment {
            for edge in entries where edge.kind == "edge" && edge.name == name {
                let start = entries.last { $0.kind == "edge" && $0.at < edge.at && ($0.name == "start" || Losses.stops.contains($0.name)) }?.at ?? 0
                if let found = clips.last(where: {
                    let left = edge.at - $0.endedAt.timeIntervalSince1970
                    return left >= least && left <= most && $0.startedAt.timeIntervalSince1970 > start
                }) { return found }
            }
            throw CocoaError(.fileNoSuchFile)
        }
        func stop(after at: Double) -> Entry? {
            entries.first { $0.kind == "edge" && $0.at > at && Losses.stops.contains($0.name) }
        }
        let certain = clips.filter { clip in
            let end = clip.endedAt.timeIntervalSince1970
            let limit = stop(after: end)?.at ?? 0
            let listed = entries.contains {
                $0.kind == "sound" && $0.name == clip.stream.rawValue && $0.at >= clip.startedAt.timeIntervalSince1970 && $0.at + 0.5 <= end
            }
            return listed && clips.contains { $0.stream == clip.stream && $0.startedAt > clip.endedAt && $0.endedAt.timeIntervalSince1970 < limit }
        }
        let files = MediaFolder(dataDirectory: folder)
        let clipFile = try files.url(for: need(clips.dropFirst(clips.count / 2).first).file)
        let videoFile = try files.url(for: need(videos.dropFirst(videos.count / 2).first)[1])
        switch kind {
        case "text":
            let words = entries.filter { $0.kind == "text" }
            func kept(_ word: String) -> Bool {
                ((try? rows(database, "SELECT moment_rowid FROM moment_texts WHERE text LIKE '%\(word)%' LIMIT 1", 1)) ?? []).isEmpty == false
            }
            let middle = try need(words.dropFirst(words.count / 2).first { word in
                guard let end = stop(after: word.at), end.at - word.at > 40, kept(word.name) else { return false }
                return true
            }).name
            _ = try rows(database, "DELETE FROM moments WHERE rowid IN (SELECT moment_rowid FROM moment_texts WHERE text LIKE '%\(middle)%')", 0)
        case "sound-row", "gone": try delete("audio_segments", String(need(need(certain.dropFirst(certain.count / 2).first).id)))
        case "quit-sound": try delete("audio_segments", String(need(clip(before: "quit", from: -1, to: 20).id)))
        case "kill-sound": try delete("audio_segments", String(need(clip(before: "kill", from: 40, to: 900).id)))
        case "video-row":
            let row = try need(rows(database, "SELECT id, ended_at FROM video_segments ORDER BY id DESC", 2).first { row in
                guard let end = Double(row[1]), let next = entries.first(where: { $0.kind == "edge" && $0.at > end - 3 && Losses.stops.contains($0.name) })
                else { return false }
                return ["locked", "asleep", "quit"].contains(next.name) && next.at - end < 10
            })
            try delete("video_segments", row[0])
        case "words":
            let row = try need(rows(database, "SELECT id FROM transcript_segments ORDER BY id LIMIT 1 OFFSET (SELECT count(*) / 2 FROM transcript_segments)", 1).first)[0]
            try delete("transcript_segments", row)
        case "sound-file": try FileManager.default.removeItem(at: clipFile)
        case "video-file": try FileManager.default.removeItem(at: videoFile)
        case "sound-cut", "video-cut":
            let handle = try FileHandle(forWritingTo: kind == "sound-cut" ? clipFile : videoFile)
            try handle.truncate(atOffset: handle.seekToEnd() / 2)
            try handle.close()
        default: throw CocoaError(.featureUnsupported)
        }
        say("PLANTED \(kind)")
    }
}

func loudness(_ samples: some Collection<Float>) -> Double {
    (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(1, samples.count))).squareRoot()
}
