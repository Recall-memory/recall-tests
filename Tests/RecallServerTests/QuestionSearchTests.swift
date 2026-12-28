import Foundation
import RecallCore
import RecallEmbeddings
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallServer
@testable import RecallStorage

private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
private let question = "What did I just say about the login button?"

private struct FarAway: EmbeddingEngine {
    let modelID = EmbeddingModel.potionBase8M.id
    let dimensions = 256
    let maxCharacters = 400
    var near = ""

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        texts.map { text in
            var vector = [Float](repeating: 0, count: dimensions)
            let isNear = purpose == .query || (!near.isEmpty && text.contains(near))
            vector[isNear ? 0 : 1] = 1
            return vector
        }
    }
}

private struct History {
    let folder: URL
    let database: RecallDatabase

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func say(_ text: String, minutesAgo: Double = 1) throws {
        let time = now.addingTimeInterval(-minutesAgo * 60)
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: time,
                endedAt: time.addingTimeInterval(4),
                speaker: "Me",
                text: text
            )
        )
    }

    func show(
        _ text: String,
        app: String = "Safari",
        title: String = "Page",
        url: String? = nil,
        ago: Double = 2
    ) throws {
        try database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(-ago * 60),
                appName: app,
                bundleID: "example." + app,
                windowTitle: title,
                url: url,
                text: text,
                source: .accessibility
            )
        )
    }

    func index(_ engine: FarAway) async throws {
        _ = try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
            .indexAll(now: { Date(timeIntervalSince1970: 1_900_000_000) })
    }

    func queries(hiding filter: ShareFilter? = nil, engine: FarAway? = nil) -> RecallQueries {
        let seen = filter.map(database.hiding) ?? database
        return RecallQueries(
            database: seen,
            searcher: ServiceSearch(database: seen, engine: engine),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
    }

    func answer(
        _ query: String,
        _ others: [String: JSONValue] = [:],
        hiding filter: ShareFilter? = nil,
        engine: FarAway? = nil
    ) async throws -> SearchReply {
        let tools = MCPTools(
            queries: queries(hiding: filter, engine: engine),
            dataFolder: folder.path
        )
        let result = await tools.call(
            "search",
            arguments: ["q": .string(query), "limit": .integer(20)].merging(others) { $1 }
        )
        guard result.objectValue?["isError"] == nil,
            case .array(let blocks) = result.objectValue?["content"],
            let text = blocks.first?.objectValue?["text"]?.stringValue
        else { throw APIError.badRequest("\(result)") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SearchReply.self, from: Data(text.utf8))
    }
}

@Test(arguments: [
    question,
    "What did I say about the login button 10 minutes ago?",
    "Did I say anything about \"the blue button\"?",
])
func anAIAppFindsARemarkByAWholeQuestion(_ asked: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue in 1.0.10.")
    try history.say("Rename the workspace menu to teams.", minutesAgo: 3)

    let reply = try await history.answer(asked)
    #expect(reply.results.map(\.speaker) == ["Me"])
    #expect(reply.results.first?.snippet.contains("continue") == true)
    #expect(reply.mode == .keyword)
    #expect(reply.note?.hasPrefix("Keyword search only.") == true)
}

@Test(arguments: [
    "What was the Supabase login error?", "What did I say about login buttons and v1.0.10?",
])
func anAnswerSaysWhenAWordOfTheQuestionMayBeMissing(_ asked: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("Cloudflare login error", title: "Cloudflare")
    try history.say("The login buttons are red in 1.0.10.")
    let note = ServiceSearch.missingWordNote

    let reply = try await history.answer(asked)
    #expect(reply.results.count == 1)
    #expect(reply.note?.hasPrefix(note + " Keyword search only.") == true)
    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    for format in ["json", "lines", "compact", "evidence"] {
        let arguments: [String: JSONValue] = ["q": .string(asked), "format": .string(format)]
        let text = "\(await tools.call("search", arguments: arguments))"
        #expect(text.contains(note), "\(format): \(text)")
    }

    let two = try await history.answer("What was the login error?")
    #expect(two.results.map(\.app) == ["Safari"])
    #expect(two.note?.contains(note) == false)
}

@Test func theShortPreviewKeepsTheNoteAboutAMissingWord() async throws {
    let history = try History()
    defer { history.remove() }
    let services = ["Cloudflare", "Heroku", "Netlify"]
    for (index, service) in services.enumerated() {
        let tail = String(repeating: "\(service.lowercased()) status row, ", count: 6)
        try history.show(
            "\(service) login error, \(tail)",
            title: service,
            ago: Double(index * 40 + 2)
        )
    }
    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    let asked: [String: JSONValue] = ["q": "What was the Supabase login error?"]
    let text = "\(await tools.call("search", arguments: asked))"
    #expect(text.contains(MCPSearchPreview.hint), "\(text)")
    let notes = ServiceSearch.missingWordNote + " Search warning omitted."
    #expect(text.contains(notes), "\(text)")
}

@Test func quotedWordsMustAlwaysMatch() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("Miller called about Berlin and the train.")

    let quoted = "Did I say \"blue button\" to Miller in Berlin on the train?"
    #expect(try await history.answer(quoted).results.isEmpty)
    let loose = "Did I say something blue to Miller in Berlin on the train?"
    #expect(try await history.answer(loose).results.count == 1)
}

@Test func aPageShowsTheLinesWithTheWordsThatWereUsed() async throws {
    let history = try History()
    defer { history.remove() }
    let filler = (1...40).map { "What did it say about row \($0)" }.joined(separator: "\n")
    try history.show(filler + "\nToast closes too early\nPriority High\n" + filler)

    let reply = try await history.answer("What priority does the toast ticket have?")
    #expect(reply.results.count == 1)
    let snippet = try #require(reply.results.first?.snippet)
    #expect(snippet.contains("Toast closes too early"), "\(snippet)")
}

private let chat = "New chat\nRefactor the parser\n" + question

@Test(arguments: [1, 60], [question, "what did I just say about the login button"])
func aQuestionSeenInAChatComesAfterItsAnswer(_ times: Int, _ asked: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.", minutesAgo: 300)
    for index in 0..<times {
        try history.show(
            chat + "\nReply \(index)",
            app: "Claude",
            title: "Chat \(index)",
            ago: Double(times - index) * 2
        )
    }

    let found = try await history.answer(asked).results
    #expect(found.first?.speaker == "Me")
    #expect(found.count == min(times + 1, 20))
    #expect(found.dropFirst().allSatisfy { $0.app == "Claude" })
    #expect(found.dropFirst().first?.windowTitle == "Chat \(times - 1)")
    let one = try await history.answer(asked, ["limit": .integer(1)]).results
    #expect(one.map(\.speaker) == ["Me"])
    let two = try await history.answer(asked, ["limit": .integer(2)]).results
    #expect(two.map(\.windowTitle) == [nil, "Chat \(times - 1)"])
}

private func sketches(in history: History) throws {
    for index in 0..<30 {
        try history.show(
            "login button draft \(index) for the \(index * 7) team",
            app: "App \(index)",
            title: "Sketch \(index)",
            ago: Double(index) + 30
        )
    }
}

@Test func theNewestPageWithTheQuestionStaysInAFullList() async throws {
    let history = try History()
    defer { history.remove() }
    try sketches(in: history)
    try history.show(chat, app: "Claude", title: "New chat", ago: 5)
    let longer = chat + "\nThinking about it\nSearching Recall\nReading two results"
    try history.show(longer, app: "Claude", title: "New chat", ago: 1)

    let found = try await history.answer(question).results
    #expect(found.count == 20)
    #expect(found.last?.startedAt == now.addingTimeInterval(-60))
    #expect(found.dropLast().allSatisfy { $0.windowTitle?.hasPrefix("Sketch") == true })
}

@Test func anAnsweredConversationInAnotherAppStaysInAFullList() async throws {
    let history = try History()
    defer { history.remove() }
    try sketches(in: history)
    try history.show("Team\n\(question)\nThat it is blue", app: "Slack", title: "Team", ago: 20)
    try history.show(chat, app: "Claude", title: "New chat", ago: 9)
    try history.show(chat + "\nThinking", app: "Claude", title: "Button colors", ago: 5)
    try history.show(chat + "\nThinking\nDone", app: "Claude", title: "Blue button", ago: 1)

    for limit in [10, 20] {
        let found = try await history.answer(question, ["limit": .integer(limit)]).results
        #expect(found.count == limit)
        #expect(found.suffix(2).map(\.windowTitle) == ["Blue button", "Team"])
        #expect(found.dropLast(2).allSatisfy { $0.windowTitle?.hasPrefix("Sketch") == true })
    }
    let short = try await history.answer(question, ["limit": .integer(9)]).results
    #expect(short.last?.windowTitle == "Blue button")
    #expect(short.dropLast().allSatisfy { $0.windowTitle?.hasPrefix("Sketch") == true })
}

@Test func aLongChatComesAfterEveryOtherWindow() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.", minutesAgo: 300)
    try history.show("\(question)\nDana: Friday, January 8", app: "Slack", title: "Team", ago: 180)
    try history.show(question, app: "ChatGPT", title: "Buttons", ago: 70)
    for index in 0..<60 {
        let text = chat + "\nReply line \(index)"
        try history.show(text, app: "Claude", title: "New chat", ago: Double(60 - index))
    }

    let found = try await history.answer(question).results
    #expect(found.count == 20)
    #expect(found.prefix(4).map(\.app) == [nil, "Claude", "ChatGPT", "Slack"])
    #expect(found.dropFirst(4).allSatisfy { $0.app == "Claude" })
}

@Test func aSpokenQuestionOrAnotherWindowGetsTheSecondPlace() async throws {
    let history = try History()
    defer { history.remove() }
    try sketches(in: history)
    try history.show(chat, app: "Claude", title: "Older", ago: 20)
    try history.show(chat + "\nThinking", app: "Claude", title: "Newer", ago: 1)
    let windows = try await history.answer(question).results
    #expect(windows.count == 20)
    #expect(windows.suffix(2).map(\.windowTitle) == ["Newer", "Older"])

    try history.say(question, minutesAgo: 25)
    let spoken = try await history.answer(question).results.suffix(2)
    #expect(spoken.map(\.kind) == [.screen, .audio])
}

@Test func aSpokenQuestionComesAfterItsAnswer() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("Login page\nThe blue button says continue", title: "Login", ago: 200)
    try history.say("what did i just say, about the LOGIN button")

    let found = try await history.answer(question).results
    #expect(found.map(\.kind) == [.screen, .audio])
}

@Test func aSpokenAnswerIsAsLongWithTheQuestionBehindIt() async throws {
    let answer = "If the invite does not arrive, just press the small blue login button."
    var snippets: [String] = []
    for hasChat in [true, false] {
        let history = try History()
        defer { history.remove() }
        try history.say(answer, minutesAgo: 9)
        if hasChat { try history.show(chat, app: "Claude", title: "New chat") }
        let results = try await history.answer(question).results
        #expect(results.count == (hasChat ? 2 : 1))
        snippets.append(results.first?.snippet ?? "")
    }
    #expect(snippets[1] == answer)
    #expect(snippets[0] == snippets[1])
}

@Test func aQuestionInATitleComesAfterItsAnswer() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.", minutesAgo: 9)
    try history.show("New chat", app: "Claude", title: question)

    let found = try await history.answer(question).results
    #expect(found.map(\.kind) == [.audio, .screen])
}

@Test func otherPagesOfTheFirstLookComeBeforeTheQuestion() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show(
        "What I did: the login button. I just want to say something about it",
        title: "Diary",
        ago: 90
    )
    try history.show(chat, app: "Claude", title: "New chat")
    try history.say("On the login page the blue button should say continue.")

    let found = try await history.answer(question).results
    #expect(found.map(\.windowTitle) == ["Diary", "New chat"])
}

@Test func aQuestionWithoutAnAnswerIsStillFound() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show(chat, app: "Claude", title: "New chat")
    try history.say("Rename the workspace menu to teams.")
    let engine = FarAway()
    try await history.index(engine)

    #expect(try await history.answer(question).results.map(\.app) == ["Claude"])
    let near = try await history.answer(question, engine: engine)
    #expect(near.results.first?.app == "Claude")
    #expect(near.note == nil)
}

@Test func aChatThatIsCloseByMeaningDoesNotHideTheAnswer() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show(chat, app: "Claude", title: "New chat")
    var engine = FarAway()
    engine.near = "Refactor"
    try await history.index(engine)
    try history.say("On the login page the blue button should say continue.", minutesAgo: 9)

    let found = try await history.answer(question, engine: engine).results
    #expect(found.map(\.kind) == [.audio, .screen])
}

@Test func aHiddenChatStaysHiddenBehindTheAnswer() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.")
    try history.show(chat, app: "Vault", title: "New chat")

    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    let found = try await history.answer(question, hiding: vault).results
    #expect(found.map(\.kind) == [.audio])
    let only = try await history.answer(question, ["kind": "screen"], hiding: vault).results
    #expect(only.isEmpty)
}

@Test(arguments: [true, false])
func aHiddenChatThatIsCloseByMeaningLeavesNoSign(_ besideAnother: Bool) async throws {
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    var engine = FarAway()
    engine.near = "Refactor"
    var replies: [SearchReply] = []
    for hasHidden in [true, false] {
        let history = try History()
        defer { history.remove() }
        if hasHidden {
            try history.show(chat + "\nHarbor plan", app: "Vault", title: "Secret", ago: 1)
        }
        if besideAnother { try history.show(chat, app: "Claude", title: "New chat", ago: 3) }
        try history.show("Crew list for the ferry", app: "Notes", title: "Ferry", ago: 20)
        try await history.index(engine)
        try history.say("On the login page the blue button should say continue.", minutesAgo: 9)

        let reply = try await history.answer(question, hiding: vault, engine: engine)
        #expect(reply.results.map(\.kind) == (besideAnother ? [.audio, .screen] : [.audio]))
        replies.append(reply)
    }
    let sameMode = replies[0].mode == replies[1].mode
    let sameResults = replies[0].results == replies[1].results
    let sameNote = replies[0].note == replies[1].note
    #expect(sameMode)
    #expect(sameResults)
    #expect(sameNote)
    let shown = "\(replies)"
    for word in ["Vault", "Harbor", "Secret", "Ferry"] {
        let isShown = shown.contains(word)
        #expect(!isShown, "\(word)")
    }
}

@Test(arguments: [false, true])
func theQuestionIsLookedUpOncePerTable(_ hasEngine: Bool) async throws {
    let history = try History()
    defer { history.remove() }
    let engine = hasEngine ? FarAway() : nil
    try history.show(chat, app: "Claude", title: "New chat")
    try history.say("On the login page the blue button should say continue.", minutesAgo: 9)
    if let engine { try await history.index(engine) }
    func lookups(_ text: String, _ others: [String: JSONValue] = [:]) async throws -> Int {
        let before = history.database.database.questionLookups
        _ = try await history.answer(text, others, engine: engine)
        return history.database.database.questionLookups - before
    }

    #expect(try await lookups(question) == 2)
    #expect(try await lookups(question, ["kind": "audio"]) == 1)
    #expect(try await lookups("login button") == 0)
    #expect(try await lookups(question, ["mode": "keyword"]) == 0)
}

@Test func thePagesBehindTheAnswerKeepEveryLimit() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("The login button is blue", title: "Colors", ago: 10)
    try history.show(chat, app: "Claude", title: "New chat", ago: 4)
    try history.say(question, minutesAgo: 6)
    func found(_ others: [String: JSONValue]) async throws -> [String] {
        try await history.answer(question, others).results.map { $0.app ?? "speech" }
    }
    func ago(_ minutes: Double) -> JSONValue {
        .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutes * 60)))
    }

    #expect(try await found([:]) == ["Safari", "Claude", "speech"])
    #expect(try await found(["until": ago(5)]) == ["Safari", "speech"])
    #expect(try await found(["app": "Safari"]) == ["Safari"])
    #expect(try await found(["kind": "screen"]) == ["Safari", "Claude"])
    #expect(try await found(["since": ago(5)]) == ["Claude"])
    #expect(try await found(["speaker": "Somebody", "kind": "audio"]) == [])
}

@Test func theLookupForTheQuestionFollowsTheHideRules() throws {
    let history = try History()
    defer { history.remove() }
    try history.show(chat, app: "Vault", title: "New chat")
    try history.show(chat + "\nThinking", app: "Claude", title: "New chat")
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])

    #expect(try history.database.moments.rowIDs(withQuestion: question).count == 2)
    let shown = try history.database.hiding(vault).moments.rowIDs(withQuestion: question)
    #expect(shown.count == 1)
}

@Test func thePagesBehindFollowTheHideRulesOnTheirOwn() throws {
    let history = try History()
    defer { history.remove() }
    try history.show(chat, app: "Vault", title: "New chat")
    try history.show(chat + "\nThinking", app: "Claude", title: "New chat")
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    let rows = try history.database.moments.rowIDs(withQuestion: question)
    #expect(rows.count == 2)

    let shown = history.database.hiding(vault).moments
    let pages = try shown.pages(among: rows, app: nil, since: nil, until: nil, mentioning: [])
    #expect(pages.count == 1)
    let hits = try shown.hits(withQuestion: question, among: Array(rows))
    #expect(hits.count == 1)
}

@Test(arguments: [20, 98, 99, 100])
func theNumberOfCandidatesFollowsTheHideRules(_ limit: Int) throws {
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    var numbers: [Int] = []
    for hasHidden in [true, false] {
        let history = try History()
        defer { history.remove() }
        if hasHidden { try history.show(chat, app: "Vault", title: "New chat") }
        try history.say(question)
        let seen = history.database.hiding(vault)
        let search = MeaningSearch(store: seen.embeddings, model: FarAway().modelID)
        let known = try seen.moments.rowIDs(withQuestion: question).count
        let candidates = SearchService.candidates(
            for: SearchRequest(query: question, limit: limit)
        )
        numbers.append(search.momentLimit(candidates, leavingOut: known))
    }
    let isSame = numbers[0] == numbers[1]
    #expect(isSame)
}

@Test func aLongChatKeepsTheNumberOfCandidatesSmall() throws {
    let history = try History()
    defer { history.remove() }
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    let model = FarAway().modelID
    let all = MeaningSearch(store: history.database.embeddings, model: model)
    let some = MeaningSearch(store: history.database.hiding(vault).embeddings, model: model)

    #expect(all.momentLimit(80, leavingOut: 500) == 580)
    #expect(some.momentLimit(80, leavingOut: 60) == 140)
    #expect(some.momentLimit(80, leavingOut: 500) == MeaningSearch.mostWithHideRules)
    #expect(some.momentLimit(300, leavingOut: 1) == MeaningSearch.mostWithHideRules)
}

@Test func otherSearchesKeepTheQuestionWhereItIs() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show(chat, app: "Claude", title: "New chat")
    try history.say("On the login page the blue button should say continue.")

    for others in [["mode": "keyword"], ["phrase": .bool(true)]] as [[String: JSONValue]] {
        #expect(try await history.answer(question, others).results.map(\.app) == ["Claude"])
    }
    let shared = try await history.queries().search(QueryParameters(["q": question]))
    #expect(shared.results.map(\.app) == ["Claude"])
}

private let sentences = [
    "Hostname is not configured under images",
    "The export to CSV takes forever with more than a hundred rows",
    "How Recall keeps your history on this Mac",
    "When you are done, close the window and the door",
    "Do not unplug the device while it is updating",
    "Can you send the harbor invoice to Dana by Friday",
    "Could you send me the harbor invoice when you are done?",
    "Will you bring the cables to the office?",
    "Could we move the standup to three",
    "What we decided in the meeting",
]

@Test(arguments: sentences)
func anExactSentenceFromAPageStaysFirst(_ sentence: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("Start\n\(sentence)\nMore below", title: "Exact", ago: 90)
    let mixed = sentence.split(separator: " ").reversed().joined(separator: " ")
    try history.show("Draft with other words, \(mixed) and much more to read", title: "Mixed")

    let found = try await history.answer(sentence).results
    #expect(found.map(\.windowTitle) == ["Exact", "Mixed"])
}

@Test func onlyAClearQuestionCountsAsOne() {
    let questions = [
        question, "what did I say about the export", "Which hostname is not configured",
        "did Anna say anything about Berlin", "how many rows did the export have",
        "Is there a ticket for the toast", "The login button, what did I say about it?",
        "Who wrote the \"harbor invoice?\"", "What's the status of the export?",
        "what's the status of the export", "who\u{2019}s my contact for the harbor",
        "what time is the launch", "what page did I open", "why didn't the export finish",
        "where am I in the setup", "Can you find what I said about the login?",
        "Can you tell me when the launch is?",
        "Can you please find what I said about the login?", "who said that about the login?",
        "how did I fix the login", "when is the launch",
        "could you tell me which hostname is missing",
    ]
    for text in questions { #expect(WholeQuestion.isAsked(text), "\(text)") }
    let others =
        sentences + [
            "What Recall does not record", "What people do not see", "Would you like a receipt",
            "Can you send the harbor invoice to Dana by Friday?",
            "Can you please send me the invoice when you are done?",
            "When the export is done, tell Dana", "Why the export failed",
            "How to reset a password",
            "What's new in version 1.0.10",
            "Did not finish the build", "Do the dishes", "Have a nice day", "login button?",
            "The blue login button?", "Will Miller called about Berlin", "What now?", "?",
            "harbor invoice what is", "How we do things here", "",
        ]
    for text in others { #expect(!WholeQuestion.isAsked(text), "\(text)") }
}

@Test func onlyADroppedFillerWordStartsASecondLook() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("invoices for the harbor")

    #expect(try await history.answer("harbor invoice").results.isEmpty)
    #expect(try await history.answer("harbor harbor invoice").results.isEmpty)
    #expect(try await history.answer("harbor's invoice").results.isEmpty)
    #expect(try await history.answer("harbor window").results.isEmpty)
    #expect(try await history.answer("the harbor invoice").results.count == 1)
    #expect(try await history.answer("What did I just say?").results.isEmpty)
    #expect(try await history.answer("What did I say about unicorns?").results.isEmpty)
    #expect(try await history.answer("What about the harbor unicorn?").results.isEmpty)
}

@Test func otherSearchesKeepLookingForEveryWord() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.")

    #expect(try await history.answer(question).results.count == 1)
    #expect(try await history.answer(question, ["mode": "keyword"]).results.isEmpty)
    #expect(try await history.answer(question, ["phrase": .bool(true)]).results.isEmpty)
    #expect(try await history.queries().search(QueryParameters(["q": question])).results.isEmpty)
    let panel = ServiceSearch(database: history.database, engine: nil)
    #expect(try await panel.localSearch(SearchRequest(query: question)).items.isEmpty)
}

@Test func theSecondLookKeepsEveryLimit() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("The login page needs a button.", minutesAgo: 90)
    try history.show("login button of the bank", app: "Vault", title: "Bank", ago: 80)
    try history.show("green login button, draft two", title: "Sketches", ago: 70)
    func found(_ others: [String: JSONValue], hiding filter: ShareFilter? = nil) async throws
        -> [String]
    {
        try await history.answer(question, others, hiding: filter).results
            .map { $0.app ?? "speech" }.sorted()
    }
    func ago(_ minutes: Double) -> JSONValue {
        .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutes * 60)))
    }

    #expect(try await found([:]) == ["Safari", "Vault", "speech"])
    #expect(try await found(["kind": "audio"]) == ["speech"])
    #expect(try await found(["app": "Safari"]) == ["Safari"])
    #expect(try await found(["since": ago(75)]) == ["Safari"])
    #expect(try await found(["until": ago(85)]) == ["speech"])
    #expect(try await found(["speaker": "Somebody", "kind": "audio"]) == [])
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    #expect(try await found([:], hiding: vault) == ["Safari", "speech"])
    #expect(try await found(["app": "Vault"], hiding: vault) == [])
    try history.show(
        "login button for the account",
        app: "Browser",
        title: "Account",
        url: "https://bank.example/start",
        ago: 60
    )
    #expect(try await found([:]) == ["Browser", "Safari", "Vault", "speech"])
    let website = ShareFilter(hosts: ["bank.example"])
    #expect(try await found([:], hiding: website) == ["Safari", "Vault", "speech"])
}

@Test(arguments: [nil, "lines", "evidence"] as [String?])
func theSecondLookHidesAKeyBesideItsName(_ format: String?) async throws {
    let history = try History()
    defer { history.remove() }
    let made = "notReal4Tests7Only2Zq9Wm5"
    try history.show("Harbor board\nSERVICE_API_KEY:\n\n\(made)\nnotes for the deploy server")

    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    var arguments: [String: JSONValue] = ["q": "What did I say about the deploy server?"]
    arguments["format"] = format.map { .string($0) }
    let text = "\(await tools.call("search", arguments: arguments))"
    #expect(text.contains("deploy server"), "\(text)")
    #expect(!text.contains(made.prefix(8)) && !text.contains(made.suffix(8)), "\(text)")
}

@Test func onlyCloseMatchesByMeaningKeepTheSecondLookAway() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("harbor crew list", title: "Crew")
    try history.say("On the login page the blue button should say continue.")
    var engine = FarAway()
    try await history.index(engine)

    let far = try await history.answer(question, engine: engine)
    #expect(far.results.map(\.speaker) == ["Me"])
    #expect(far.note == nil)
    let nothing = try await history.answer("What did I say about unicorns?", engine: engine)
    #expect(nothing.results.count == 2)
    #expect(nothing.note == SearchService.weakMatchNote)

    engine.near = "harbor"
    let other = try History()
    defer { other.remove() }
    try other.show("harbor crew list", title: "Crew")
    try await other.index(engine)
    try other.say("On the login page the blue button should say continue.")
    let close = try await other.answer(question, engine: engine)
    #expect(close.results.map(\.kind) == [.screen])
}
