import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private let rephAndQuote = "\u{0D4E}\""

@Test func searchQueryDropsAQuoteGluedToALetter() {
    #expect(SearchQuery.ftsQuery(from: rephAndQuote) == "\"\u{0D4E}\"")
    #expect(SearchQuery.ftsQuery(from: rephAndQuote + "*") == "\"\u{0D4E}\"*")
    #expect(SearchQuery.ftsQuery(from: "\u{0D4E}*") == "\"\u{0D4E}\"*")
}

@Test func searchFindsAWordWithCombiningAccents() throws {
    let store = try TempDatabase().open()
    try store.insert(makeMoment("re\u{0301}sume\u{0301} notes"))

    #expect(try store.search("re\u{0301}sume\u{0301}").count == 1)
}

@Test func searchFindsAWordWithAPrivateUseCharacter() throws {
    let store = try TempDatabase().open()
    try store.insert(makeMoment("Checkout with \u{F8FF}Pay today"))

    #expect(try store.search("\u{F8FF}Pay").count == 1)
}

@Test(arguments: [rephAndQuote, "a \(rephAndQuote) b", rephAndQuote + "*"])
func searchWithAQuoteGluedToALetterDoesNotThrow(query: String) throws {
    let store = try TempDatabase().open()
    try store.insert(makeMoment("hello"))

    _ = try store.search(query)
}

@Test func phraseQuotesAllTokensWithoutInterpretingOperatorsOrPrefixes() {
    let input = #"red "OR" blue-green*"#
    #expect(SearchQuery.ftsQuery(from: input, phrase: true) == "text : \"red OR blue green\"")
    #expect(SearchQuery.ftsQuery(from: input) == "\"red\" \"OR\" \"blue green\"*")
    #expect(SearchQuery.ftsQuery(from: "***", phrase: true) == nil)
}

@Test func aLongPastedTextLooksForItsLongestDifferentWords() throws {
    let words = (0..<3_000).map { number in
        number % 3 == 0 ? "the" : number % 10 == 1 ? "wonderful\(number)" : "word\(number)"
    }
    let query = try #require(SearchQuery.ftsQuery(from: words.joined(separator: " ")))
    let terms = query.split(separator: " ")

    #expect(terms.count == SearchQuery.mostWords)
    #expect(Set(terms).count == terms.count)
    #expect(!terms.contains("\"the\""))
    #expect(terms.prefix(2) == ["\"wonderful1\"", "\"wonderful11\""])
}

@Test(arguments: [1, 5, 64]) func anOrdinarySearchKeepsEveryWord(count: Int) {
    let words = (0..<count).map { $0 % 2 == 0 ? "the" : "word\($0)" }
    let query = SearchQuery.ftsQuery(from: words.joined(separator: " ") + "*")

    #expect(query == words.map { "\"\($0)\"" }.joined(separator: " ") + "*")
}

@Test func pastingAWholePageFindsThatPage() throws {
    let store = try TempDatabase().open()
    let page = (0..<2_000).map { $0 % 4 == 0 ? "the" : "word\($0)" }.joined(separator: " ")
    try store.insert(makeMoment(page))
    try store.insert(makeMoment("the word1 word2 of another page"))

    #expect(try store.search(page).map(\.moment.text) == [page])
}

@Test func aPastedPageThatStartsWithCommonWordsIsStillFound() throws {
    let store = try TempDatabase().open()
    let common = (0..<64).map { "menu\($0)" }
    let page = (common + (0..<2_000).map { "sentence\($0)" }).joined(separator: " ")
    try store.insert(makeMoment(page))
    for number in 0..<150 {
        try store.insert(makeMoment((common + ["other\(number)"]).joined(separator: " ")))
    }

    #expect(try store.search(page, limit: 120).map(\.moment.text) == [page])
}

@Test func aLongTypedSentenceKeepsAllItsWords() throws {
    let store = try TempDatabase().open()
    let sentence =
        "the shed by the garden needs a new roof before the rain comes and the paint in the "
        + "shed by the fence needs to dry before we put the tools back in the shed"
    try store.insert(makeMoment(sentence))
    try store.insert(makeMoment(sentence.replacingOccurrences(of: "tools", with: "pots")))

    #expect(SearchQuery.ftsQuery(from: sentence)?.split(separator: " ").count == 34)
    #expect(try store.search(sentence).map(\.moment.text) == [sentence])
}

@Test(arguments: [
    ("\u{5EAD}\u{306E}\u{8A2D}\u{8A08}", "\u{8A2D}\u{8A08}"),
    ("\u{4ECA}\u{5929}\u{8BA8}\u{8BBA}\u{82B1}\u{56ED}", "\u{82B1}\u{56ED}"),
    ("\u{0E2A}\u{0E27}\u{0E19}\u{0E2A}\u{0E27}\u{0E22}", "\u{0E2A}\u{0E27}\u{0E22}"),
])
func aWordInsideTextWithoutSpacesIsNotFoundYet(text: String, word: String) throws {
    let store = try TempDatabase().open()
    try store.insert(makeMoment(text))

    #expect(try store.search(text).count == 1)
    #expect(try store.search(word).isEmpty)
    #expect(try store.search(word + "*").isEmpty)
}

@Test func aShortLastWordOfALongSearchIsNotLookedUp() {
    let words = (10..<(10 + SearchQuery.mostWords)).map { "planword\($0)" }
    let long = words.joined(separator: " ")

    #expect(!SearchQuery.looksUpLastWord(of: long + " thx*"))
    #expect(SearchQuery.looksUpLastWord(of: long + " planwordlonger*"))
    #expect(SearchQuery.looksUpLastWord(of: words.dropLast().joined(separator: " ") + " thx*"))
    #expect(!SearchQuery.looksUpLastWord(of: " "))
}

@Test func aLooserQueryLeavesOutAtMostOneOfThreeWords() {
    func query(_ most: [String], all: [String] = []) -> String? {
        SearchQuery.ftsQuery(from: LooseWords(all: all, most: most))
    }
    #expect(query([]) == nil)
    #expect(query(["--"]) == nil)
    #expect(query(["login*"]) == #""login"*"#)
    #expect(query(["login*", "red"]) == #""login"* AND "red""#)
    #expect(
        query(["Next.js", "16", "error*"])
            == #"(("Next js" AND ("16" OR "error"*)) OR ("16" AND "error"*))"#
    )
}

@Test func aLooserQueryNeverLeavesOutQuotedWords() {
    #expect(
        SearchQuery.ftsQuery(from: LooseWords(all: ["blue button"], most: ["Miller", "Berlin"]))
            == #""blue button" AND "Miller" AND "Berlin""#
    )
    #expect(
        SearchQuery.ftsQuery(from: LooseWords(all: ["blue button"], most: ["a", "b", "c"]))
            == #""blue button" AND (("a" AND ("b" OR "c")) OR ("b" AND "c"))"#
    )
}

private func writtenOut(_ all: [String], _ most: [String]) -> String {
    func quoted(_ word: String) -> String {
        word.hasSuffix("*") ? "\"\(word.dropLast())\"*" : "\"\(word)\""
    }
    let groups =
        most.count < 3
        ? [most] : most.indices.map { left in most.indices.filter { $0 != left }.map { most[$0] } }
    return groups.map { group in
        "(\((all + group).map(quoted).joined(separator: " AND ")))"
    }.joined(separator: " OR ")
}

private func holds(_ line: [String], _ wanted: String) -> Bool {
    if wanted.hasSuffix("*") { return line.contains { $0.hasPrefix(wanted.dropLast()) } }
    let parts = wanted.split(separator: " ").map(String.init)
    return line.indices.contains { line[$0...].starts(with: parts) }
}

@Test(arguments: 2...8, [[], ["blue button"]] as [[String]])
func theShortQueryFindsWhatTheWrittenOutOneFinds(_ count: Int, _ quoted: [String]) throws {
    let database = try TempDatabase().openDatabase()
    let names = ["login", "invoice", "harbor", "table", "column", "version", "release", "crew"]
    let vocabulary = names + names.map { $0 + "s" } + ["blue", "button", "red", "page"]
    var random = SeededGenerator(seed: UInt64(count) * 31 + UInt64(quoted.count) + 1)
    var lines: [[String]] = []
    func add(_ line: [String]) throws {
        lines.append(line)
        try database.moments.insert(
            makeMoment(
                line.joined(separator: " "),
                at: 1_800_000_000 + Double(lines.count - 1) * 60
            )
        )
    }
    for choice in 0..<(1 << count) {
        let line = names.prefix(count).enumerated().filter { choice >> $0.offset & 1 == 1 }.map(
            \.element
        )
        try add(line + ["page", "blue", "button"])
    }
    for index in 0..<200 {
        var line = (0..<Int.random(in: 4...30, using: &random)).map { _ in
            vocabulary.randomElement(using: &random) ?? ""
        }
        if index.isMultiple(of: 2) { line += ["blue", "button"] }
        try add(line)
    }
    func found(_ query: String) throws -> Set<Int> {
        let statement = try database.database.prepare(
            """
            SELECT m.timestamp FROM moments_fts JOIN moments AS m ON m.rowid = moments_fts.rowid
            WHERE moments_fts MATCH ?1
            """
        )
        try statement.bind(query, at: 1)
        var places: Set<Int> = []
        while try statement.step() {
            places.insert(Int((statement.double(at: 0) - 1_800_000_000) / 60))
        }
        return places
    }

    let most = names.prefix(count).enumerated().map { $0.isMultiple(of: 2) ? $1 : $1 + "*" }
    let wanted = lines.indices.filter { place in
        quoted.allSatisfy { holds(lines[place], $0) }
            && most.count { !holds(lines[place], $0) } <= (count > 2 ? 1 : 0)
    }
    let short = try #require(SearchQuery.ftsQuery(from: LooseWords(all: quoted, most: most)))
    #expect(!wanted.isEmpty && wanted.count < lines.count)
    #expect(try found(short) == Set(wanted))
    #expect(try found(writtenOut(quoted, most)) == Set(wanted))
}

@Test func rowsWithTheQuestionCanBeLeftOut() throws {
    let database = try TempDatabase().openDatabase()
    let asked = "What's \"blue\" NOT button*?"
    let texts = ["button or blue", "say what's blue, not BUTTON or"]
    for (index, text) in texts.enumerated() {
        let time = 1_800_000_000 + Double(index) * 60
        try database.moments.insert(makeMoment(text, at: time))
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: Date(timeIntervalSince1970: time),
                endedAt: Date(timeIntervalSince1970: time + 5),
                speaker: "Me",
                text: text
            )
        )
    }
    let pages = try database.moments.rowIDs(withQuestion: asked)
    let speech = try database.transcripts.rowIDs(withQuestion: asked)
    #expect(pages.count == 1 && speech.count == 1)
    #expect(try database.moments.rowIDs(withQuestion: "?").isEmpty)

    let words = LooseWords(all: [], most: ["blue", "button", "or"])
    for loose in [nil, words] {
        for inOnePass in [true, false] {
            for best in [1, 5] {
                let found = try database.moments.bestAndNewest(
                    "blue button or",
                    loosely: loose,
                    best: best,
                    newest: 5,
                    mentioning: ["Untitled", "elsewhere"],
                    leavingOut: pages,
                    inOnePass: inOnePass
                )
                #expect((found.best + found.newest).map(\.moment.text) == [texts[0]])
                let heard = try database.transcripts.bestAndNewest(
                    "blue button or",
                    loosely: loose,
                    best: best,
                    newest: 5,
                    speaker: "Me",
                    leavingOut: speech,
                    inOnePass: inOnePass
                )
                #expect((heard.best + heard.newest).map(\.record.text) == [texts[0]])
            }
        }
    }
    let all = try database.moments.bestAndNewest("blue button or", best: 5, newest: 5)
    #expect(all.best.count == 2)
}

@Test(arguments: ["1.0.10", "v1.0.10", "V1.0.10"])
func aLooserQueryFindsAVersionWithAndWithoutItsLetter(_ version: String) {
    let words = LooseWords(all: [], most: [version])
    #expect(SearchQuery.ftsQuery(from: words) == #"("1 0 10" OR "v1 0 10")"#)
}

@Test(arguments: [[], ["blue button"]] as [[String]])
func aLongPageWithEveryWordComesBeforeShortOnesThatLackOne(_ quoted: [String]) throws {
    let database = try TempDatabase().openDatabase()
    let names = ["login", "invoice", "harbor", "table", "column", "version"]
    let filler = (0..<1_000).map { "filler\($0 % 300)" }
    func insert(_ words: [String], _ index: Int) throws {
        let text = (words + quoted).joined(separator: " ")
        try database.moments.insert(makeMoment(text, at: 1_800_000_000 + Double(index) * 60))
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 60),
                endedAt: Date(timeIntervalSince1970: 1_800_000_030 + Double(index) * 60),
                speaker: "Me",
                text: text
            )
        )
    }
    try insert(filler + names, 0)
    for index in 1...24 {
        try insert(names.enumerated().filter { $0.offset != index % 6 }.map(\.element), index)
    }
    for index in 25...80 { try insert(Array(filler.prefix(100)), index) }

    let words = LooseWords(all: quoted, most: names.map { $0 + "*" })
    let pages = try database.moments.bestAndNewest("", loosely: words, best: 10, newest: 5)
    let speech = try database.transcripts.bestAndNewest("", loosely: words, best: 10, newest: 5)
    #expect(pages.best.count == 10 && speech.best.count == 10)
    #expect(pages.best.first?.moment.text.hasPrefix("filler0") == true)
    #expect(speech.best.first?.record.text.hasPrefix("filler0") == true)
    let filtered = try database.moments.bestAndNewest(
        "",
        loosely: words,
        best: 10,
        newest: 5,
        mentioning: ["Untitled", "elsewhere"]
    )
    #expect(filtered.best.map(\.moment.text) == pages.best.map(\.moment.text))
}
