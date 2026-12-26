import Foundation

struct CapturedText: Equatable, Sendable {
    enum Style: Equatable, Sendable {
        case body, heading, label, caption, gap
    }

    struct Piece: Equatable, Sendable {
        var style: Style
        var source: Range<String.Index>?
        var literal = ""
    }

    static let aside = "Also on screen"
    static let separator = "  ·  "
    static let labelsAtTheEdge = 4
    static let labelsInTheMiddle = 6
    static let repliesAfterATime = 4
    static let longestSummarized = 4_000
    static let longestTidied = 20_000

    private(set) var pieces: [Piece] = []

    private enum Kind {
        case blank, label, phrase, sentence
    }

    private struct Line {
        let range: Range<String.Index>
        var kind: Kind
        let words: Int
        let isTitle: Bool
        let isTime: Bool
    }

    init(_ text: String) {
        var lines = Self.lines(of: text)
        guard !Self.isLaidOut(lines, in: text), let body = Self.settle(&lines) else {
            pieces = [Piece(style: .body, source: text.startIndex..<text.endIndex)]
            return
        }
        var labels: [[Line]] = []
        var start = lines.startIndex
        for index in body {
            write(lines[start..<index], before: true, aside: &labels)
            add(.body, lines[index].range)
            start = index + 1
        }
        write(lines[start...], before: false, aside: &labels)
        guard !labels.isEmpty else { return }
        gap()
        pieces.append(Piece(style: .caption, literal: Self.aside))
        for run in labels {
            pieces.append(Piece(style: .label, literal: "\n"))
            flow(run)
        }
    }

    func readingOrder(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard let caption = pieces.firstIndex(where: { $0.style == .caption }) else {
            return ranges
        }
        let quiet = pieces[caption...].compactMap(\.source)
        var next = quiet.startIndex
        var first: [Range<String.Index>] = []
        var last: [Range<String.Index>] = []
        for range in ranges {
            while next < quiet.endIndex, quiet[next].upperBound <= range.lowerBound { next += 1 }
            if next < quiet.endIndex, quiet[next].lowerBound <= range.lowerBound {
                last.append(range)
            } else {
                first.append(range)
            }
        }
        return first + last
    }

    static func gist(of text: String, limit: Int = 280) -> String {
        let text = String(text.prefix(longestSummarized))
        var gist = ""
        for piece in CapturedText(text).pieces where [.body, .heading].contains(piece.style) {
            guard let source = piece.source else { continue }
            let line = text[source].prefix(limit).split(whereSeparator: \.isNewline)
                .joined(separator: " ")
            guard !line.isEmpty else { continue }
            gist += (gist.isEmpty ? "" : "\n") + line
            if gist.count >= limit { break }
        }
        return String((gist.isEmpty ? text : gist).prefix(limit))
    }

    private mutating func write(_ run: ArraySlice<Line>, before: Bool, aside: inout [[Line]]) {
        let isEdge = pieces.isEmpty || !before
        var run = Array(run)
        let isSpaced = run.contains { $0.kind == .blank }
        run.removeAll { $0.kind == .blank }
        guard !run.isEmpty else {
            if isSpaced, before { gap() }
            return
        }
        let isLong = run.count >= (isEdge ? Self.labelsAtTheEdge : Self.labelsInTheMiddle)
        var heading: Line?
        if before, let last = run.last, last.isTitle, last.words > 1 || !isLong {
            heading = last
            run.removeLast()
        }
        let times = run.indices.filter { run[$0].isTime }
        if isLong, isEdge, let first = times.first, let last = times.last {
            let start = run[first].words > 2 ? first : max(0, first - 1)
            let end = min(run.count, last + 1 + Self.repliesAfterATime)
            for (part, isTalk) in [
                (run[..<start], false), (run[start..<end], true), (run[end...], false),
            ] {
                if !isTalk, part.count >= Self.labelsAtTheEdge {
                    aside.append(Array(part))
                } else {
                    for line in part { add(.body, line.range) }
                }
            }
        } else if isLong, isEdge {
            aside.append(run)
        } else if isLong, times.isEmpty {
            gap()
            flow(run)
            gap()
        } else {
            for line in run { add(.body, line.range) }
        }
        if let heading {
            gap()
            add(.heading, heading.range)
        }
    }

    private mutating func gap() {
        guard let last = pieces.last, last.style != .gap else { return }
        pieces.append(Piece(style: .gap, literal: "\n\n"))
    }

    private mutating func add(_ style: Style, _ range: Range<String.Index>) {
        if let last = pieces.last, last.style != .gap {
            pieces.append(Piece(style: .body, literal: "\n"))
        }
        pieces.append(Piece(style: style, source: range))
    }

    private mutating func flow(_ run: [Line]) {
        for (index, line) in run.enumerated() {
            if index > 0 { pieces.append(Piece(style: .label, literal: Self.separator)) }
            pieces.append(Piece(style: .label, source: line.range))
        }
    }

    private static func lines(of text: String) -> [Line] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { row in
            let trimmed = row.drop(while: \.isWhitespace)
            let words = trimmed.split(whereSeparator: \.isWhitespace)
            let hasLetter = trimmed.contains(where: \.isLetter)
            let isTime = words.count <= 6 && trimmed.count <= 40 && words.contains(where: isClock)
            return Line(
                range: row.startIndex..<row.endIndex,
                kind: kind(of: trimmed, words: words.count, hasLetter: hasLetter),
                words: words.count,
                isTitle: hasLetter && !isTime
                    && trimmed.first.map { $0.isLetter && !$0.isLowercase } == true,
                isTime: isTime
            )
        }
    }

    private static func isClock(_ word: Substring) -> Bool {
        let parts = word.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count > 1, (1...2).contains(parts[0].count) else { return false }
        return parts[0].allSatisfy(\.isNumber) && parts[1].prefix(2).count == 2
            && parts[1].prefix(2).allSatisfy(\.isNumber)
    }

    private static func kind(of row: Substring, words: Int, hasLetter: Bool) -> Kind {
        guard let last = row.last(where: { !$0.isWhitespace }) else { return .blank }
        if "{};".contains(last) || row.hasPrefix("$ ") { return .sentence }
        guard hasLetter else { return row.count > 60 ? .sentence : .label }
        let wide =
            row.unicodeScalars.contains { (0x2E80...0x9FFF).contains($0.value) }
            || row.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
        if "。！？".contains(last) || (wide && row.count > 16) { return .sentence }
        if ".?!".contains(last), words > 2 { return .sentence }
        if words > 7 || row.count > 60 { return .sentence }
        return words > 4 || row.count > 32 ? .phrase : .label
    }

    private static func isLaidOut(_ lines: [Line], in text: String) -> Bool {
        let shaped = lines.count {
            $0.kind != .blank && text[$0.range].first?.isWhitespace == true
        }
        return shaped > 2 && shaped * 10 >= lines.count
    }

    private static func settle(_ lines: inout [Line]) -> [Int]? {
        let original = lines
        guard original.contains(where: { $0.kind == .sentence }) else { return nil }
        for index in lines.indices where original[index].kind == .phrase {
            let near = original[max(0, index - 2)..<min(lines.count, index + 3)]
            let labels = near.count { $0.kind == .label }
            if labels > 2, !near.contains(where: { $0.kind == .sentence }) {
                lines[index].kind = .label
            }
        }
        return lines.indices.filter { [.sentence, .phrase].contains(lines[$0].kind) }
    }
}

extension CapturedText {
    static func snippet(_ found: String, in text: String, limit: Int = 200) -> String {
        guard text.utf8.count <= longestTidied else { return found }
        let parts = found.components(separatedBy: "**")
        let marks = parts.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        let plain = flat(parts.joined()).trimmingCharacters(in: CharacterSet(charactersIn: "… "))
        let whole = flat(text)
        guard !plain.isEmpty, let place = whole.range(of: plain) else { return found }
        let pieces = CapturedText(text).pieces
        guard pieces.count > 1 else { return found }
        let sources = pieces.filter { [.body, .heading].contains($0.style) }.compactMap(\.source)
        guard !marks.isEmpty else {
            let word = whole[...place.lowerBound].split(whereSeparator: \.isWhitespace).count - 1
            let start = text.split(whereSeparator: \.isWhitespace)[word].startIndex
            let rest = sources.drop { $0.upperBound <= start }
            guard let first = rest.first else { return found }
            let isCut = first.lowerBound < start && !flat(text[first.lowerBound..<start]).isEmpty
            let shown = rest.map { flat(text[max($0.lowerBound, start)..<$0.upperBound]) }
            return String(((isCut ? "…" : "") + shown.joined(separator: " ")).prefix(limit))
        }
        let lines = sources.map { flat(text[$0]) }.filter { !$0.isEmpty }
        guard let first = lines.firstIndex(where: { !words(marks, in: $0).isEmpty }) else {
            return found
        }
        var line = lines[first...].joined(separator: " ")
        if let match = words(marks, in: line).first,
            line.distance(from: line.startIndex, to: match.lowerBound) > 40
        {
            let near = line.index(match.lowerBound, offsetBy: -24)
            let start = line[near..<match.lowerBound].firstIndex(of: " ") ?? near
            line = "…" + line[start...].drop { $0 == " " }
        }
        line = String(line.prefix(limit))
        for word in words(marks, in: line).reversed() {
            line.replaceSubrange(word, with: "**\(line[word])**")
        }
        return line
    }

    private static func flat(_ text: some StringProtocol) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func words(_ marks: [String], in line: String) -> [Range<String.Index>] {
        func isWord(_ index: String.Index) -> Bool {
            line[index].isLetter || line[index].isNumber
        }
        var ranges: [Range<String.Index>] = []
        for mark in Set(marks) where !mark.isEmpty {
            var start = line.startIndex
            while start < line.endIndex,
                let range = line.range(
                    of: mark,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: start..<line.endIndex
                )
            {
                start = range.upperBound
                let opens =
                    range.lowerBound > line.startIndex
                    && isWord(line.index(before: range.lowerBound))
                let closes = range.upperBound < line.endIndex && isWord(range.upperBound)
                if !opens, !closes { ranges.append(range) }
            }
        }
        var kept: [Range<String.Index>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound })
        where kept.last.map({ $0.upperBound <= range.lowerBound }) ?? true {
            kept.append(range)
        }
        return kept
    }
}
