import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

func check(
    _ holds: Bool,
    _ label: String,
    at location: SourceLocation = #_sourceLocation
) {
    #expect(holds, "\(label)", sourceLocation: location)
}

private enum PlaceKind: Sendable {
    case plain, search, pullRequest, ticket, call, errorPage
}

private struct Place: Equatable, Sendable {
    let word: String
    let rule: String
    let bundleID: String
    let host: String?
    let address: String?
    var kind = PlaceKind.plain

    var hiding: Rules { host.map { Rules(hosts: [$0]) } ?? Rules(apps: [rule]) }

    func address(own: String, number: Int) -> String? {
        switch kind {
        case .search: "https://duckduckgo.com/?q=ledger+\(own)"
        case .pullRequest: "https://github.com/sam/\(own)/pull/7"
        case .ticket: "https://acme.atlassian.net/browse/LEDG-\(number)"
        case .plain, .call, .errorPage: address
        }
    }

    func words(number: Int) -> Set<String> {
        switch kind {
        case .ticket: [word, "ledg-\(number)"]
        case .call where host != nil: [word, "google meet", "meet.google.com"]
        default: [word]
        }
    }

    var appName: String { host == nil ? word.capitalized : "Browser \(word)" }

    static func app(_ word: String, suffix: String = "") -> Place {
        let rule = "example.\(word)"
        return Place(
            word: word,
            rule: rule,
            bundleID: rule + suffix,
            host: nil,
            address: nil
        )
    }

    static func site(_ word: String, prefix: String, port: String = "") -> Place {
        Place(
            word: word,
            rule: "example.browser",
            bundleID: "example.browser",
            host: "\(word).example",
            address: "https://\(prefix)\(word).example\(port)/ledger"
        )
    }
}

extension Place {
    static func page(_ word: String, host: String, kind: PlaceKind, path: String = "") -> Place {
        Place(
            word: word,
            rule: "example.browser",
            bundleID: "example.browser",
            host: host,
            address: "https://\(host)/\(path)",
            kind: kind
        )
    }
}

private let pelican = Place.app("pelican")
private let walnut = Place.app("walnut")
private let searchEngine = Place.page("duckduckgo", host: "duckduckgo.com", kind: .search)
private let pullRequests = Place.page("github", host: "github.com", kind: .pullRequest)
private let tickets = Place.page("atlassian", host: "acme.atlassian.net", kind: .ticket)
private let meet = Place.page(
    "roomcall",
    host: "meet.google.com",
    kind: .call,
    path: "abc-defg-hij"
)
private let errorPage = Place.page("basalt", host: "basalt.example", kind: .errorPage)
private let zoom = Place(
    word: "zoom",
    rule: "us.zoom.xos",
    bundleID: "us.zoom.xos",
    host: nil,
    address: nil,
    kind: .call
)
private let marble = Place.site("marble", prefix: "www.")
private let unnamed = Place(word: "thistle", rule: "", bundleID: "", host: nil, address: nil)
private let unnamedPage = Place(
    word: "quartz",
    rule: "",
    bundleID: "",
    host: "quartz.example",
    address: "https://quartz.example/ledger"
)
private let places = [
    pelican, walnut, .app("saffron", suffix: ".app.k1"), .app("cobalt", suffix: ".webapp.k1"),
    marble, unnamedPage,
    .site("lantern", prefix: "docs.", port: ":8443"), unnamed, searchEngine, pullRequests, tickets,
    meet, errorPage, zoom,
]
private let folderPath = "/Users/sam/Code/ledger"

private struct Record {
    let place: Place
    let start: Date
    let end: Date
    let words: Set<String>
}

private struct Span {
    let rule: String
    let start: Date
    let end: Date
}

private enum Saved {
    case page(Moment, Record)
    case pin(Pin, Record)
    case speech(TranscriptRecord)

    var record: Record? {
        switch self {
        case .page(_, let record), .pin(_, let record): record
        case .speech: nil
        }
    }
}

private struct Rules {
    var apps: Set<String> = []
    var hosts: Set<String> = []
    var spans: [Span] = []

    func hides(_ record: Record) -> Bool {
        if apps.contains(record.place.rule) { return true }
        if record.place.rule.isEmpty, !apps.isEmpty { return true }
        if let host = record.place.host, hosts.contains(host) { return true }
        return spans.contains { span in
            span.start <= record.end && record.start < span.end
                && (record.place.rule.isEmpty || record.place.rule == span.rule)
        }
    }

    func settings(
        apps: [String]? = nil,
        hosts: [String]? = nil,
        spanRules: [String]? = nil
    ) throws -> Data {
        let spans = zip(spans, spanRules ?? spans.map(\.rule)).map { span, rule in
            JSONValue.object([
                "bundleID": .string(rule),
                "start": .number(span.start.timeIntervalSinceReferenceDate),
                "end": .number(span.end.timeIntervalSinceReferenceDate),
            ])
        }
        return try JSONEncoder().encode(
            JSONValue.object([
                "claudeHiddenBundleIDs": .array(
                    (apps ?? self.apps.sorted()).map(JSONValue.string)
                ),
                "claudeHiddenHosts": .array((hosts ?? self.hosts.sorted()).map(JSONValue.string)),
                "aiHiddenIntervals": .array(spans),
            ])
        )
    }
}

private struct Call {
    let method: String
    let name: String
    let arguments: [String: JSONValue]

    static func tool(_ name: String, _ arguments: [String: JSONValue] = [:]) -> Call {
        Call(method: "tools/call", name: name, arguments: arguments)
    }

    static func prompt(_ name: String, _ arguments: [String: JSONValue] = [:]) -> Call {
        Call(method: "prompts/get", name: name, arguments: arguments)
    }

    static let context = Call(method: "resources/read", name: "", arguments: [:])

    var parameters: JSONValue {
        method == "resources/read"
            ? .object(["uri": .string("recall://context/current")])
            : .object(["name": .string(name), "arguments": .object(arguments)])
    }

    func ending(at now: Date) -> Call {
        let ranged = [
            "get_timeline", "get_transcript", "get_web_searches", "get_recent_activity",
            "get_recent_errors", "get_open_threads",
        ]
        guard ranged.contains(name) else { return self }
        var fixed = arguments
        if fixed["until"] == nil { fixed["until"] = stamp(now) }
        let hours = ["1h": 1.0, "2h": 2, "3h": 3, "3d": 72]
        if let back = fixed["since"]?.stringValue.flatMap({ hours[$0] }) {
            fixed["since"] = stamp(now.addingTimeInterval(-3_600 * back))
        }
        return .tool(name, fixed)
    }
}

private func stamp(_ date: Date) -> JSONValue {
    .string(date.formatted(.iso8601))
}

private func day(_ date: Date) -> JSONValue {
    let style = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    return .string(date.formatted(style))
}

private struct History {
    private var random: RandomHistory
    private let hasMeaning: Bool
    let server: MCPServer
    private var saved: [Saved] = []
    var rules = Rules()

    var records: [Record] { saved.compactMap(\.record) }
    var folder: URL { random.folder }
    var settingsFile: URL { folder.appendingPathComponent(UserSettings.fileName) }
    var database: RecallDatabase { random.database }
    var now: Date { random.now }
    var rng: SeededGenerator {
        get { random.random }
        set { random.random = newValue }
    }

    init(
        seed: UInt64,
        meaning: Bool,
        now: Date? = nil,
        wrapping: (ServiceSearch, URL) -> any SearchProviding = { search, _ in search }
    ) throws {
        random = try RandomHistory(
            seed: seed,
            modelID: EmbeddingModel.bgeSmallEnglish.id,
            now: now ?? Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        )
        hasMeaning = meaning
        server = MCPServer(
            queries: RecallQueries(
                database: random.database,
                searcher: wrapping(
                    ServiceSearch(
                        database: random.database,
                        engine: meaning ? random.engine : nil
                    ),
                    random.folder.appendingPathComponent(UserSettings.fileName)
                ),
                control: RecordingControl(dataDirectory: random.folder),
                dataDirectory: random.folder
            )
        )
    }

    func remove() { random.remove() }

    private mutating func insert(_ item: Saved) throws {
        switch item {
        case .page(let page, _): try database.moments.insert(page)
        case .pin(let pin, _): try database.pins.insert(pin)
        case .speech(let line): try database.transcripts.insert(line)
        }
        saved.append(item)
    }

    func withoutHidden() throws -> History {
        var twin = try History(seed: 1, meaning: false, now: now)
        twin.rules = rules
        for item in saved where item.record.map(rules.hides) != true {
            try twin.insert(item)
        }
        try Data(contentsOf: settingsFile).write(to: twin.settingsFile, options: .atomic)
        return twin
    }

    private mutating func newWord() -> String { random.newWord() }

    mutating func pick<T>(_ items: [T]) -> T { random.pick(items) }

    mutating func chance(_ outOf: Int) -> Bool { random.chance(outOf) }

    mutating func save(
        _ place: Place,
        secondsAgo: Int,
        lasting: Int = 0,
        isError: Bool = false,
        isSearch: Bool = false
    ) throws {
        let title = newWord()
        let own = newWord()
        let number = 1_000 + saved.count
        let start = now.addingTimeInterval(-Double(secondsAgo))
        let end = min(now, start.addingTimeInterval(Double(lasting)))
        let search = "https://www.google.com/search?q=ledger+\(own)"
        let address = place.address(own: own, number: number)
        let page = Moment(
            timestamp: start,
            appName: place.appName,
            bundleID: place.bundleID,
            windowTitle: place.kind == .errorPage
                ? "404 Not Found" : "\(place.word) \(title) ledger",
            url: address ?? (isSearch ? search : nil),
            text: isError
                ? "TypeError: ledger \(own) \(place.word) is undefined"
                : "ledger plan \(own) \(place.word)",
            source: .accessibility,
            updatedAt: end > start ? end : nil
        )
        let words = place.words(number: number).union([title, own])
        try insert(.page(page, Record(place: place, start: start, end: end, words: words)))
    }

    mutating func pin(_ place: Place, secondsAgo: Int) throws {
        let title = newWord()
        let number = 1_000 + saved.count
        let time = now.addingTimeInterval(-Double(secondsAgo))
        let pin = Pin(
            time: time,
            app: place.appName,
            bundleID: place.bundleID.isEmpty ? nil : place.bundleID,
            title: "\(place.word) \(title)",
            url: place.address(own: title, number: number)
        )
        let words = place.words(number: number).union([title])
        try insert(.pin(pin, Record(place: place, start: time, end: time, words: words)))
    }

    mutating func say(_ text: String, secondsAgo: Int, lasting: Int = 4) throws {
        let start = now.addingTimeInterval(-Double(secondsAgo))
        try insert(
            .speech(
                TranscriptRecord(
                    stream: .mic,
                    startedAt: start,
                    endedAt: start.addingTimeInterval(Double(lasting)),
                    speaker: "Speaker 2",
                    text: text
                )
            )
        )
    }

    func index() async throws {
        guard hasMeaning else { return }
        try await random.index(at: now)
    }

    private mutating func spelled(_ host: String) -> String {
        pick([
            host, host.uppercased(), "https://\(host)/ledger?x=1", "\(host):8443", "*.\(host)",
            " \(host) ",
        ])
    }

    mutating func use(_ new: Rules) throws {
        rules = new
        let apps = new.apps.sorted().map { chance(2) ? $0.uppercased() : $0 }
        let hosts = new.hosts.sorted().map { spelled($0) }
        let spanRules = new.spans.map { chance(2) ? $0.rule.uppercased() : $0.rule }
        try new.settings(apps: apps, hosts: hosts, spanRules: spanRules)
            .write(to: settingsFile, options: .atomic)
    }

    func reply(to call: Call) async throws -> String {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": .string(call.method),
            "params": call.parameters,
        ])
        let data = try #require(await server.handle(try JSONEncoder().encode(request)))
        return String(decoding: data, as: UTF8.self).lowercased()
    }

    var words: (hidden: Set<String>, shown: Set<String>) {
        var hidden: Set<String> = []
        var shown: Set<String> = []
        for record in records {
            if rules.hides(record) {
                hidden.formUnion(record.words)
            } else {
                shown.formUnion(record.words)
            }
        }
        return (hidden.subtracting(shown), shown)
    }

    @discardableResult
    func expectNothingHidden(in call: Call, _ label: String) async throws -> Bool {
        let text = try await reply(to: call)
        let (hidden, shown) = words
        let asked = "\(call.arguments)".lowercased()
        let leaked = hidden.filter { text.contains($0) && !asked.contains($0) }.sorted()
        check(leaked.isEmpty, failureText(label, "\(leaked), \(call), \(rules)"))
        check(!text.contains("cannot read the sharing settings"), label)
        return shown.contains(where: text.contains)
    }
}

extension History {
    mutating func saveSomething() throws {
        let place = pick(places)
        let secondsAgo =
            chance(3)
            ? Int.random(in: 7_200..<259_200, using: &rng) : Int.random(in: 1..<7_200, using: &rng)
        switch Int.random(in: 0..<8, using: &rng) {
        case 0: try pin(place, secondsAgo: secondsAgo)
        case 1:
            let long = records.filter { $0.end > $0.start }
            let moment = long.isEmpty || chance(4) ? nil : pick(long)
            try say(
                "I'll send the ledger plan by Friday",
                secondsAgo: moment.map { Int(now.timeIntervalSince($0.start)) - 1 } ?? secondsAgo
            )
        default:
            if place.kind == .call {
                let ago = max(secondsAgo, 900)
                try say("We talked about the ledger", secondsAgo: ago - 30, lasting: 40)
                return try save(place, secondsAgo: ago, lasting: 600)
            }
            try save(
                place,
                secondsAgo: secondsAgo,
                lasting: chance(3) ? Int.random(in: 1..<900, using: &rng) : 0,
                isError: chance(3),
                isSearch: chance(3)
            )
        }
    }

    mutating func randomRules() -> Rules {
        var new = Rules()
        for host in places.compactMap(\.host) where chance(3) { new.hosts.insert(host) }
        for rule in Set(places.map(\.rule)).subtracting([""]).sorted() {
            if chance(5) { new.apps.insert(rule) }
            if chance(4) {
                let start = edge()
                let length = Double(Int.random(in: 1..<7_200, using: &rng))
                new.spans.append(
                    Span(rule: rule, start: start, end: start.addingTimeInterval(length))
                )
            }
        }
        return new
    }

    mutating func hideSome() throws {
        var hidden = 0
        repeat {
            try use(randomRules())
            hidden = records.filter(rules.hides).count
        } while words.hidden.isEmpty || min(hidden, records.count - hidden) * 4 < records.count
    }

    private mutating func edge() -> Date {
        guard !records.isEmpty else { return now }
        let record = pick(records)
        return pick([record.start, record.end]).addingTimeInterval(pick([-1, 0, 1]))
    }

    private mutating func range() -> [String: JSONValue] {
        let first = edge()
        var second = edge()
        if second == first { second += 1 }
        switch Int.random(in: 0..<4, using: &rng) {
        case 0: return [:]
        case 1: return ["since": stamp(first)]
        case 2: return ["since": .string("3d")]
        default: return ["since": stamp(min(first, second)), "until": stamp(max(first, second))]
        }
    }

    private mutating func namedApp() -> String {
        let place = pick(places.filter { !$0.bundleID.isEmpty })
        return chance(2) ? place.appName : place.bundleID
    }

    private static let questions = [
        "ledger", "ledger plan", "ledgr plan", "led*", "\"ledger plan\"", "TypeError ledger",
        "what was the ledger plan", "when did I open the ledger",
        "What happened in the last 100 hours?", "What was I doing 5 hours ago?",
    ]

    private mutating func question() -> [String: JSONValue] {
        var arguments = ["q": JSONValue.string(pick(Self.questions))]
        if chance(4) { arguments["app"] = .string(namedApp()) }
        if chance(4) { arguments["kind"] = .string(pick(["screen", "audio", "all"])) }
        return arguments
    }

    mutating func wideQuestion() -> Call {
        var arguments = range().merging(question()) { $1 }
        if chance(3) { arguments["q"] = .string(pick(pick(records).words.sorted())) }
        arguments["limit"] = .integer(AskTool.maxLimit)
        return .tool(AskTool.name, arguments)
    }

    static let callNames = MCPTools.names + ["standup", "week", "now", "context"]

    mutating func randomCall(from names: [String] = Self.callNames) -> Call {
        let name = pick(names)
        var arguments = range()
        if name != "get_open_threads", chance(2) {
            arguments["limit"] = .integer(pick([1, 2, 5, 20]))
        }
        switch name {
        case "search":
            arguments["q"] = .string(pick(Self.questions))
            if chance(2) { arguments["mode"] = .string(pick(["keyword", "hybrid", "meaning"])) }
            if chance(2) { arguments["kind"] = .string(pick(["screen", "audio", "all"])) }
            if chance(4) { arguments["cwd"] = .string(folderPath) }
            if chance(5) {
                arguments["group"] = .string("day")
            } else if chance(2) {
                arguments["format"] = .string(pick(["json", "lines", "compact", "evidence"]))
            }
            if chance(6) { arguments["app"] = .string(namedApp()) }
            if chance(8) { arguments["speaker"] = .string("Speaker 2") }
            if chance(8) {
                arguments["phrase"] = .bool(true)
                arguments["mode"] = .string("keyword")
            }
        case AskTool.name:
            arguments.merge(question()) { $1 }
        case "get_transcript":
            if chance(4) {
                arguments = ["conversations": .integer(pick([1, 3]))]
            } else if chance(4) {
                arguments = ["micOnly": .bool(true)]
            }
        case "get_open_threads":
            if !chance(4) { arguments = ["since": .string(pick(["1h", "2h", "3h"]))] }
        case "get_digest":
            arguments = ["date": chance(2) ? .string(pick(["today", "yesterday"])) : day(edge())]
        case "get_recent_activity":
            if chance(2) { arguments["format"] = .string("compact") }
            if chance(4) { arguments["cwd"] = .string(folderPath) }
        case "get_current_context":
            arguments = chance(2) ? ["cwd": .string(folderPath)] : [:]
        case "standup":
            return .prompt(name, chance(2) ? ["date": day(edge())] : [:])
        case "week":
            return .prompt(name, chance(2) ? ["folders": .string(folderPath)] : [:])
        case "now":
            return .prompt(name, ["minutes": .string(pick(["30", "60", "120"]))])
        case "context":
            return .context
        default: break
        }
        return .tool(name, arguments)
    }
}

@Test(arguments: 1...32)
func hiddenPlacesNeverReachAnAIAppInAnyOrder(seed: UInt64) async throws {
    var history = try History(seed: seed, meaning: true)
    defer { history.remove() }
    for _ in 0..<16 { try history.saveSomething() }
    try await history.index()
    try history.use(history.randomRules())
    var useful = 0
    for step in 0..<60 {
        switch Int.random(in: 0..<8, using: &history.rng) {
        case 0: try history.saveSomething()
        case 1: try history.use(history.randomRules())
        case 2: try await history.index()
        default:
            let call = history.randomCall()
            let label = "seed \(seed), step \(step)"
            if try await history.expectNothingHidden(in: call, label) { useful += 1 }
        }
    }
    #expect(useful >= 5, "seed \(seed) had only \(useful) replies with something in them")
}

private let lastTwoHours: [String: JSONValue] = ["since": .string("2h")]

private func wideCalls(until now: Date) -> [Call] {
    let question = lastTwoHours.merging(["q": .string("ledger")]) { $1 }
    return [.tool("search", question), .tool(AskTool.name, question)]
        + wideCallsWithoutAQuestion(until: now)
}

private func wideCallsWithoutAQuestion(until now: Date) -> [Call] {
    let since = lastTwoHours
    return [
        .tool("get_timeline", since), .tool("get_transcript", since),
        .tool("get_digest", ["date": day(now)]), .tool("get_web_searches", since),
        .tool("get_recent_activity", since), .tool("get_current_context"),
        .tool("get_recent_errors", since), .tool("get_open_threads", since),
        .prompt("now", ["minutes": .string("30")]), .prompt("standup", ["date": day(now)]),
        .context,
    ]
}

@Test(arguments: [pelican, marble])
private func everyToolNamesAPlaceUntilItIsHidden(place: Place) async throws {
    var history = try History(seed: 1, meaning: false)
    defer { history.remove() }
    for minute in 1...12 {
        try history.save(
            place,
            secondsAgo: minute * 60,
            lasting: 50,
            isError: minute % 3 == 1,
            isSearch: minute.isMultiple(of: 2)
        )
    }
    try history.say("I'll send the ledger plan by Friday", secondsAgo: 290)
    let calls = wideCalls(until: try #require(history.records.first).start)
    #expect(Set(calls.map(\.name)).isSuperset(of: MCPTools.names))

    let words = history.records.reduce(into: Set<String>()) { $0.formUnion($1.words) }
    for call in calls where place.host == nil || call.name != "get_web_searches" {
        let text = try await history.reply(to: call)
        #expect(words.contains(where: text.contains), "\(call)")
    }
    try history.use(place.hiding)
    for call in calls {
        try await history.expectNothingHidden(in: call, place.word)
    }
}

@Test(arguments: 1...8)
func askingForAHiddenAppLooksLikeAskingForOneNeverRecorded(seed: UInt64) async throws {
    let never = "volcano"
    var history = try History(seed: seed, meaning: false)
    defer { history.remove() }
    for _ in 0..<30 { try history.saveSomething() }
    try history.save(pelican, secondsAgo: 60)
    try history.use(Rules(apps: [pelican.rule]))

    let range = [
        "since": stamp(history.now.addingTimeInterval(-259_200)), "until": stamp(history.now),
    ]
    func calls(_ word: String) -> [Call] {
        let named = range.merging(["q": .string("ledger"), "app": .string(word)]) { $1 }
        let asked = range.merging(["q": .string(word)]) { $1 }
        let formats = ["json", "lines", "evidence"]
        return formats.flatMap { format in
            [named, asked].map { arguments in
                .tool("search", arguments.merging(["format": .string(format)]) { $1 })
            }
        } + [.tool(AskTool.name, named), .tool(AskTool.name, asked)]
    }
    for (hidden, unknown) in zip(calls(pelican.word), calls(never)) {
        let clock = AskTool.Clock(now: history.now, zone: .current)
        let (first, second) = try await AskTool.$clock.withValue(clock) {
            (try await history.reply(to: hidden), try await history.reply(to: unknown))
        }
        check(
            first.replacingOccurrences(of: pelican.word, with: "#")
                == second.replacingOccurrences(of: never, with: "#"),
            failureText("seed \(seed)", "\(hidden)")
        )
    }
}

private func expectSameReply(
    to call: Call,
    from history: History,
    and clean: History,
    _ label: String
) async throws -> Set<String> {
    var replies: Set<String> = []
    var cleanReplies: Set<String> = []
    for _ in 0..<6 where replies.isDisjoint(with: cleanReplies) {
        replies.insert(try await history.reply(to: call))
        cleanReplies.insert(try await clean.reply(to: call))
    }
    check(
        !replies.isDisjoint(with: cleanReplies),
        failureText(label, "\(call), \(history.rules), \(replies), \(cleanReplies)")
    )
    return replies
}

@discardableResult
private func expectSameRepliesWithoutHiddenRecords(
    to calls: [Call],
    from history: History,
    _ label: String
) async throws -> Int {
    let shown = history.words.shown
    var useful = 0
    let clean = try history.withoutHidden()
    defer { clean.remove() }
    for call in calls {
        let replies = try await expectSameReply(
            to: call.ending(at: history.now),
            from: history,
            and: clean,
            label
        )
        if replies.contains(where: { shown.contains(where: $0.contains) }) { useful += 1 }
    }
    return useful
}

@Test(arguments: 1...16)
func toolsWithoutAQuestionReplyTheSameWithoutHiddenRecords(seed: UInt64) async throws {
    var history = try History(seed: seed, meaning: false)
    defer { history.remove() }
    for _ in 0..<30 { try history.saveSomething() }
    try history.hideSome()
    let names = History.callNames.filter { !["search", AskTool.name].contains($0) }
    let calls = (0..<40).map { _ in history.randomCall(from: names) }
    let useful = try await expectSameRepliesWithoutHiddenRecords(
        to: calls,
        from: history,
        "seed \(seed)"
    )
    #expect(useful >= 3, "seed \(seed) had only \(useful) replies with something in them")
}

private struct AskResults: Equatable {
    let results: [String]
    let history: [String]
    let about: [String: JSONValue]

    init(_ reply: String) throws {
        let message = try JSONDecoder().decode(JSONValue.self, from: Data(reply.utf8))
        guard case .array(let content) = message.objectValue?["result"]?.objectValue?["content"],
            let text = content.first?.objectValue?["text"]?.stringValue
        else { throw CocoaError(.coderReadCorrupt) }
        let answer = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        let fields = try #require(answer.objectValue)
        guard case .array(let items) = fields["results"] else {
            throw CocoaError(.coderReadCorrupt)
        }
        results = try Self.sorted(items)
        if case .array(let items) = fields["history"] {
            history = try Self.sorted(items)
        } else {
            history = []
        }
        about = fields.filter { ["asOf", "timeZone", "weak", "read", "note"].contains($0.key) }
    }

    private static func sorted(_ items: [JSONValue]) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try items.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.sorted()
    }
}

@Test(arguments: 1...16)
func askFindsTheSameResultsWithoutHiddenRecords(seed: UInt64) async throws {
    var history = try History(seed: seed, meaning: false)
    defer { history.remove() }
    for _ in 0..<12 { try history.saveSomething() }
    try history.hideSome()
    let clean = try history.withoutHidden()
    defer { clean.remove() }
    let clock = AskTool.Clock(now: history.now, zone: .current)
    var useful = 0
    for _ in 0..<30 {
        let call = history.wideQuestion()
        let (first, second) = try await AskTool.$clock.withValue(clock) {
            (try await history.reply(to: call), try await clean.reply(to: call))
        }
        let (answer, cleanAnswer) = (try AskResults(first), try AskResults(second))
        try #require(answer.results.count < AskTool.maxLimit)
        check(
            answer == cleanAnswer,
            failureText("seed \(seed)", "\(call), \(history.rules)")
        )
        if !answer.results.isEmpty { useful += 1 }
    }
    #expect(useful >= 5, "seed \(seed) had only \(useful) answers with something in them")
}

private struct Special: Sendable {
    let place: Place
    let tool: String
    let shows: String
}

@Test(arguments: [
    Special(place: searchEngine, tool: "get_web_searches", shows: "duckduckgo"),
    Special(place: pullRequests, tool: "get_current_context", shows: "pr sam/"),
    Special(place: tickets, tool: "get_current_context", shows: "ledg-"),
    Special(place: zoom, tool: "get_current_context", shows: "last call: zoom"),
    Special(place: meet, tool: "get_current_context", shows: "last call: google meet"),
    Special(place: errorPage, tool: "get_recent_errors", shows: "404 not found"),
])
private func aSpecialPlaceIsNotShownOnceHidden(special: Special) async throws {
    var history = try History(seed: 5, meaning: false)
    defer { history.remove() }
    try history.save(special.place, secondsAgo: 900, lasting: 600)
    try history.say("We talked about the ledger", secondsAgo: 870, lasting: 40)
    let before = try await history.reply(to: .tool(special.tool))
    #expect(before.contains(special.shows), "\(before)")

    try history.use(special.place.hiding)
    let calls = wideCalls(until: history.now)
    for call in calls {
        try await history.expectNothingHidden(in: call, special.place.word)
        let text = try await history.reply(to: call)
        check(!text.contains(special.shows), failureText(special.place.word, "\(call)"))
    }
    try await expectSameRepliesWithoutHiddenRecords(
        to: wideCallsWithoutAQuestion(until: history.now),
        from: history,
        special.place.word
    )
}

private enum Rare: CaseIterable, Sendable {
    case onlyOlder, openAtTheStart, hideEndsWhileOpen, hideStartsWhileOpen, hideWhileOpen
    case hiddenTwice
}

@Test(arguments: Rare.allCases)
private func rareMomentsStayOutOfReplies(rare: Rare) async throws {
    var history = try History(seed: 7, meaning: false)
    defer { history.remove() }
    let now = history.now
    var rules = Rules(apps: [pelican.rule])
    func onlyHidden(from start: Double, to end: Double) -> Rules {
        let span = Span(
            rule: pelican.rule,
            start: now.addingTimeInterval(-start),
            end: now.addingTimeInterval(-end)
        )
        return Rules(spans: [span])
    }
    switch rare {
    case .onlyOlder:
        for hour in 26...28 { try history.save(walnut, secondsAgo: hour * 3_600, lasting: 600) }
        for minute in [5, 90, 300] {
            try history.save(pelican, secondsAgo: minute * 60, lasting: 120, isError: true)
        }
    case .openAtTheStart:
        try history.save(pelican, secondsAgo: 10_800, lasting: 7_000, isError: true)
        try history.save(walnut, secondsAgo: 9_000, lasting: 2_700)
        try history.save(walnut, secondsAgo: 60)
    case .hideEndsWhileOpen:
        try history.save(pelican, secondsAgo: 3_600, lasting: 2_400)
        try history.save(walnut, secondsAgo: 900, lasting: 60)
        rules = onlyHidden(from: 5_400, to: 2_400)
    case .hideStartsWhileOpen:
        try history.save(pelican, secondsAgo: 3_600, lasting: 2_400)
        try history.save(walnut, secondsAgo: 900, lasting: 60)
        rules = onlyHidden(from: 1_800, to: 0)
    case .hideWhileOpen:
        try history.save(pelican, secondsAgo: 3_600, lasting: 2_400, isError: true)
        try history.save(walnut, secondsAgo: 900, lasting: 60)
        rules = onlyHidden(from: 2_700, to: 2_100)
    case .hiddenTwice:
        for minute in [100, 30] {
            try history.save(pelican, secondsAgo: minute * 60, lasting: 120, isError: true)
        }
        try history.save(walnut, secondsAgo: 3_600, lasting: 60)
        rules.apps = []
        rules.spans =
            onlyHidden(from: 6_060, to: 5_820).spans + onlyHidden(from: 1_860, to: 1_620).spans
    }
    try history.use(rules)
    #expect(history.words.hidden.contains(pelican.word))
    let calls = wideCalls(until: now)
    for call in calls { try await history.expectNothingHidden(in: call, "\(rare)") }
    try await expectSameRepliesWithoutHiddenRecords(
        to: wideCallsWithoutAQuestion(until: now),
        from: history,
        "\(rare)"
    )
}

@Test(arguments: ["json", "lines", "compact", "evidence"])
func aSearchOverOnlyHiddenThingsRepliesAsIfNothingWasThere(format: String) async throws {
    var history = try History(seed: 11, meaning: false)
    defer { history.remove() }
    try history.save(walnut, secondsAgo: 10_800, lasting: 60)
    try history.save(pelican, secondsAgo: 3_600, lasting: 60)
    try history.save(walnut, secondsAgo: 600, lasting: 60)
    let call = Call.tool(
        "search",
        [
            "q": .string("ledger"), "format": .string(format),
            "since": stamp(history.now.addingTimeInterval(-4_000)),
            "until": stamp(history.now.addingTimeInterval(-3_000)),
        ]
    )
    #expect(try await history.reply(to: call).contains(pelican.word))

    try history.use(pelican.hiding)
    try await history.expectNothingHidden(in: call, format)
    let clean = try history.withoutHidden()
    defer { clean.remove() }
    _ = try await expectSameReply(to: call, from: history, and: clean, format)
}

private struct HidesWhileSearching: SearchProviding {
    let search: any SearchProviding
    let settings: Data
    let file: URL

    var supportedModes: [SearchMode] { search.supportedModes }
    var meaningNote: String? { search.meaningNote }

    func search(_ request: SearchRequest) async throws -> SearchReply {
        let reply = try await search.search(request)
        try settings.write(to: file, options: .atomic)
        return reply
    }

    func reading(_ database: RecallDatabase) -> any SearchProviding {
        HidesWhileSearching(search: search.reading(database), settings: settings, file: file)
    }
}

@Test(arguments: ["json", "lines", "compact", "evidence", "ask"])
func aPlaceHiddenDuringASearchStaysOutOfTheAnswer(format: String) async throws {
    let settings = try pelican.hiding.settings()
    var history = try History(seed: 3, meaning: true) { search, file in
        HidesWhileSearching(search: search, settings: settings, file: file)
    }
    defer { history.remove() }
    try history.save(pelican, secondsAgo: 300)
    try history.save(walnut, secondsAgo: 600)
    history.rules = pelican.hiding
    let question: [String: JSONValue] = ["q": .string("ledger"), "limit": .integer(5)]
    let call: Call =
        format == "ask"
        ? .tool(AskTool.name, question)
        : .tool("search", question.merging(["format": .string(format)]) { $1 })
    let showsWalnut = try await history.expectNothingHidden(in: call, format)
    #expect(showsWalnut)
}

@Test func aHiddenPlaceStaysHiddenWhileOtherRulesChange() async throws {
    var history = try History(seed: 9, meaning: false)
    defer { history.remove() }
    for minute in 1...12 {
        let place = minute.isMultiple(of: 2) ? pelican : walnut
        try history.save(place, secondsAgo: minute * 60, isError: true, isSearch: true)
    }
    try history.use(pelican.hiding)
    let file = history.settingsFile
    let versions = try [
        pelican.hiding.settings(), Rules(apps: [pelican.rule, walnut.rule]).settings(),
    ]
    let changing = Task.detached {
        var turn = 0
        while !Task.isCancelled {
            try versions[turn % 2].write(to: file, options: .atomic)
            turn += 1
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    let hidden = history.words.hidden
    let end = ContinuousClock.now + .seconds(180)
    var useful = 0
    var rounds = 0
    while rounds < 10 || (useful < 20 && ContinuousClock.now < end) {
        rounds += 1
        for call in wideCalls(until: history.now) {
            let text = try await history.reply(to: call)
            check(!hidden.contains(where: text.contains), failureText("seed 9", "\(call)"))
            if text.contains(walnut.word) { useful += 1 }
        }
    }
    changing.cancel()
    do {
        try await changing.value
    } catch is CancellationError {}
    #expect(useful >= 20)
}
