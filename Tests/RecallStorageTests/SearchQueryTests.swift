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
            == #"("16" AND "error"*) OR ("Next js" AND "error"*) OR ("Next js" AND "16")"#
    )
}

@Test func aLooserQueryNeverLeavesOutQuotedWords() {
    #expect(
        SearchQuery.ftsQuery(from: LooseWords(all: ["blue button"], most: ["Miller", "Berlin"]))
            == #""blue button" AND "Miller" AND "Berlin""#
    )
    #expect(
        SearchQuery.ftsQuery(from: LooseWords(all: ["blue button"], most: ["a", "b", "c"]))
            == #"("blue button" AND "b" AND "c") OR ("blue button" AND "a" AND "c")"#
            + #" OR ("blue button" AND "a" AND "b")"#
    )
}

@Test(arguments: ["1.0.10", "v1.0.10", "V1.0.10"])
func aLooserQueryFindsAVersionWithAndWithoutItsLetter(_ version: String) {
    let words = LooseWords(all: [], most: [version])
    #expect(SearchQuery.ftsQuery(from: words) == #"("1 0 10" OR "v1 0 10")"#)
}
