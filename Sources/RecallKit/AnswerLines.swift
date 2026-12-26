import Foundation

public enum AnswerLines {
    public static let maxCharacters = 240

    public static func excerpt(
        of text: String,
        for query: String,
        preserving snippet: String = "",
        ignoringMasks: Bool = false
    ) -> String? {
        let wanted = words(in: query)
        let phrase = AdjacentWords(query)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var best: (index: Int, score: Int)?
        for (index, whole) in lines.enumerated() {
            let line = ignoringMasks ? whole.replacing(/\[REDACTED:[^\]]*\]/, with: "…") : whole
            if let phrase, line.count <= maxCharacters, phrase.matches(line) {
                best = (index, wanted.count)
                break
            }
            let score = words(in: line).intersection(wanted).count
            if score > (best?.score ?? 0) {
                best = (index, score)
            }
        }
        guard let best else { return nil }
        if let phrase, phrase.matches(snippet), !phrase.matches(lines[best.index]) {
            return nil
        }
        let around = lines[max(best.index - 1, 0)...min(best.index + 1, lines.count - 1)]
            .joined(separator: " / ")
        return [around, lines[best.index]].first { $0.count <= maxCharacters }
    }

    static func words(in text: String) -> Set<String> {
        Set(
            text.lowercased().split { !$0.isLetter && !$0.isNumber }
                .filter { $0.count > 1 }
                .map(String.init)
        )
    }
}

struct AdjacentWords {
    private let terms: [Substring]

    init?(_ query: String) {
        guard query.utf8.count <= 256, query.contains(where: \.isWhitespace),
            query.allSatisfy({ $0.isLetter || $0.isNumber || $0.isWhitespace })
        else { return nil }
        terms = Self.fold(query).split(whereSeparator: \.isWhitespace)
        guard (2...12).contains(terms.count) else { return nil }
    }

    func matches(_ text: String) -> Bool {
        guard text.utf8.count <= 4096 else { return false }
        return Self.fold(text).split(whereSeparator: { $0 == "…" || $0.isNewline }).contains {
            part in
            let words = part.split { !$0.isLetter && !$0.isNumber }
            return words.indices.contains { words[$0...].starts(with: terms) }
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
