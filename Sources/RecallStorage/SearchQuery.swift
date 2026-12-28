import Foundation

package struct LooseWords: Equatable, Sendable {
    package var all: [String]
    package var most: [String]

    package init(all: [String], most: [String]) {
        self.all = all
        self.most = most
    }

    package var mayMissOne: Bool { most.count > 2 }
}

package enum SearchQuery {
    package static let mostWords = 64
    private static let wordsLookedAt = 256

    static func ftsQuery(from userText: String, phrase: Bool = false) -> String? {
        if phrase {
            return quoted(userText[...]).map { "text : " + $0 }
        }
        let terms = tellingWords(userText.split(whereSeparator: \.isWhitespace).compactMap(term))
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }

    static func ftsQuery(from words: LooseWords) -> String? {
        let all = words.all.compactMap { eitherVersion($0[...]) }
        let most = words.most.compactMap { eitherVersion($0[...]) }
        guard words.mayMissOne, most.count > 1 else {
            let wanted = all + most
            return wanted.isEmpty ? nil : wanted.joined(separator: " AND ")
        }
        return most.indices.map { left in
            let others = all + most.indices.filter { $0 != left }.map { most[$0] }
            return "(\(others.joined(separator: " AND ")))"
        }.joined(separator: " OR ")
    }

    private static func eitherVersion(_ word: Substring) -> String? {
        guard let written = term(from: word) else { return nil }
        guard word.wholeMatch(of: /[vV]?[0-9]+(\.[0-9]+)+/) != nil else { return written }
        let bare = word.first?.isLetter == true ? word.dropFirst() : word
        guard let number = quoted(bare), let named = quoted("v\(bare)") else { return written }
        return "(\(number) OR \(named))"
    }

    package static func tellingWords<Word: Hashable & StringProtocol>(_ words: [Word]) -> [Word] {
        guard words.count > mostWords else { return words }
        var seen: Set<Word> = []
        var different: [Word] = []
        for word in words where seen.insert(word).inserted {
            different.append(word)
            if different.count == wordsLookedAt { break }
        }
        let lengths = different.map(\.utf8.count)
        return different.indices
            .sorted { (lengths[$1], $0) < (lengths[$0], $1) }
            .prefix(mostWords).sorted().map { different[$0] }
    }

    package static func looksUpLastWord(of userText: String) -> Bool {
        let terms = userText.split(whereSeparator: \.isWhitespace).compactMap(term)
        return terms.last.map(tellingWords(terms).contains) ?? false
    }

    private static func term(from word: Substring) -> String? {
        let isPrefix = word.unicodeScalars.last == "*"
        guard let quoted = quoted(word) else { return nil }
        return isPrefix ? quoted + "*" : quoted
    }

    private static func quoted(_ word: Substring) -> String? {
        let pieces = word.unicodeScalars.split { !isWordPart($0) }.map(String.init)
        guard !pieces.isEmpty else { return nil }
        return "\"\(pieces.joined(separator: " "))\""
    }

    package static func isWordPart(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .nonspacingMark, .spacingMark, .enclosingMark,
            .decimalNumber, .letterNumber, .otherNumber,
            .privateUse:
            return true
        default:
            return false
        }
    }
}
