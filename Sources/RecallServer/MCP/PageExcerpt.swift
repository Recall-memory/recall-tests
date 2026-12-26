import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct PageExcerpt {
    static let standard = 200
    static let evidence = 98
    static let maxBytes = 480
    private static let redactor = Redactor()

    var query: String
    var phrase = false
    var answerLines = false
    var length = standard

    func replacement(
        for snippet: String,
        shownSoFar: String? = nil,
        text: String,
        title: String = "",
        url: String? = nil
    ) -> String? {
        let shown = Self.wholeMasked(text)
        guard Self.hidesMore(shown, than: text) || Self.hides(title: title, url: url) else {
            return nil
        }
        guard shown != MCPTools.withheldSnippet else { return shown }
        let found = excerpt(of: Self.unmarked(shown), near: snippet)
        let before = [snippet, shownSoFar ?? snippet]
        return Self.shows(found, whatWasHiddenIn: before) ? MCPTools.withheldSnippet : found
    }

    private func excerpt(of page: String, near snippet: String) -> String {
        if answerLines,
            let lines = AnswerLines.excerpt(of: page, for: query, ignoringMasks: true)
        {
            return lines
        }
        let words = PageWords(page)
        for wanted in anchors(in: MCPTools.visible(snippet)) {
            guard let place = words.place(of: wanted) else { continue }
            let part = words.cut(around: place, length: length, maxBytes: Self.maxBytes)
            return part.isEmpty ? MCPTools.withheldSnippet : part
        }
        return MCPTools.withheldSnippet
    }

    private static func shows(_ excerpt: String, whatWasHiddenIn before: [String]) -> Bool {
        let hidden = before.flatMap { text in
            let visible = MCPTools.visible(text)
            return redactor.secrets(in: visible) + redactor.secrets(in: unmarked(visible))
        }
        guard !hidden.isEmpty else { return false }
        let page = PageWords(excerpt)
        let words = Set(page.folded)
        func isTelling(_ word: String) -> Bool {
            word.count > 3 || word.contains(where: \.isNumber)
        }
        func showsShort(_ part: String) -> Bool {
            let all = PageWords(part).folded
            guard !all.contains(where: isTelling) else { return false }
            if !all.isEmpty { return page.place(of: all) != nil }
            return part.split(whereSeparator: \.isWhitespace).contains {
                $0 != "/" && !$0.contains("[REDACTED:") && excerpt.contains($0)
            }
        }
        return hidden.contains { secret in
            let telling = PageWords(secret.text).folded.filter(isTelling)
            if telling.contains(where: words.contains) { return true }
            let parts = secret.text.components(separatedBy: " / ")
                .filter { $0.contains { !$0.isWhitespace && $0 != "/" } }
            return parts.prefix(1).contains(where: showsShort)
        }
    }

    private static func hidesMore(_ masked: String, than text: String) -> Bool {
        let visible = MCPTools.visible(text)
        guard masked != visible else { return false }
        func unlabeled(_ text: String) -> String {
            unmarked(text).replacing(/\[REDACTED:[^\]\s]*\]/, with: "[REDACTED:]")
        }
        return unlabeled(masked) != unlabeled(visible)
    }

    private static func wholeMasked(_ text: String, isURL: Bool = false) -> String {
        isURL ? MCPTools.outgoing(text, isURL: true) : MCPTools.outgoingSnippet(text)
    }

    private static func hides(title: String, url: String?) -> Bool {
        if hidesMore(wholeMasked(title), than: title) { return true }
        guard let url else { return false }
        return hidesMore(wholeMasked(url, isURL: true), than: url)
    }

    private static func unmarked(_ text: String) -> String {
        [MomentStore.highlightStart, MomentStore.highlightEnd].reduce(text) {
            $0.replacingOccurrences(of: $1, with: "", options: .literal)
        }
    }

    private func anchors(in snippet: String) -> [[String]] {
        let asked = PageWords(query).folded
        if phrase { return [asked] }
        let pieces = snippet.components(separatedBy: MomentStore.highlightStart)
        let marked = pieces.indices.filter { $0 % 2 == 1 && $0 < pieces.count - 1 }
            .map { PageWords(pieces[$0]).folded }
        let found = Self.longestFirst(marked) + Self.longestFirst(asked.map { [$0] })
        guard marked.isEmpty else { return found.filter { !$0.isEmpty } }
        let lines = Self.unmarked(snippet).replacingOccurrences(of: "…", with: " ")
            .components(separatedBy: .newlines)
            .flatMap { $0.components(separatedBy: " / ") }
            .map { PageWords($0).folded }
        let starts = lines.map { Array($0.prefix(4)) }
        let shorter = lines.filter { $0.count > 1 }.map { Array($0.dropLast().prefix(4)) }
        let near = (starts + shorter).filter { !$0.isEmpty }
        return near.filter { $0.count > 2 } + near.filter { $0.count < 3 }
            + found.filter { !$0.isEmpty }
    }

    private static func longestFirst(_ anchors: [[String]]) -> [[String]] {
        anchors.enumerated().sorted { first, second in
            let sizes = (first.element.joined().count, second.element.joined().count)
            return sizes.0 != sizes.1 ? sizes.0 > sizes.1 : first.offset < second.offset
        }.map(\.element)
    }
}

struct PageWords {
    private static let maskStart = Array("[REDACTED:")

    private let characters: [Character]
    private let masks: [Range<Int>]
    private let ranges: [Range<Int>]
    let folded: [String]

    init(_ text: String) {
        let characters = Array(
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        )
        var masks: [Range<Int>] = []
        var ranges: [Range<Int>] = []
        var index = 0
        while index < characters.count {
            if characters[index] == "[",
                characters[index...].starts(with: Self.maskStart),
                let close = characters[index...].firstIndex(of: "]")
            {
                masks.append(index..<close + 1)
                index = close + 1
                continue
            }
            guard Self.isWordPart(characters[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < characters.count, Self.isWordPart(characters[index]) { index += 1 }
            ranges.append(start..<index)
        }
        self.characters = characters
        self.masks = masks
        self.ranges = ranges
        folded = ranges.map {
            String(characters[$0])
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
    }

    private static func isWordPart(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    func place(of wanted: [String]) -> Range<Int>? {
        guard let first = wanted.first, wanted.count <= folded.count else { return nil }
        for index in 0...(folded.count - wanted.count) where folded[index] == first {
            let last = index + wanted.count - 1
            guard folded[index...last].elementsEqual(wanted) else { continue }
            let place = ranges[index].lowerBound..<ranges[last].upperBound
            guard !masks.contains(where: { $0.overlaps(place) }) else { continue }
            return place
        }
        return nil
    }

    func cut(around place: Range<Int>, length: Int, maxBytes: Int) -> String {
        var start = max(0, min(place.lowerBound - length / 4, characters.count - length))
        while start > 0, start < place.lowerBound, characters[start - 1] != " " { start += 1 }
        var end = start
        var bytes = 0
        while end < characters.count, end - start < length {
            bytes += String(characters[end]).utf8.count
            guard bytes <= maxBytes else { break }
            end += 1
        }
        if end < characters.count {
            var stop = end
            while stop > place.upperBound, characters[stop] != " " { stop -= 1 }
            if stop > place.upperBound { end = stop }
        }
        for mask in masks {
            if mask.contains(start), start != mask.lowerBound { start = mask.upperBound }
            if mask.contains(end), end != mask.lowerBound { end = mask.lowerBound }
        }
        guard start < end else { return "" }
        let part = String(characters[start..<end]).trimmingCharacters(in: .whitespaces)
        return (start > 0 ? "…" : "") + part + (end < characters.count ? "…" : "")
    }
}
