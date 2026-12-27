import Foundation
import RecallCore
import RecallKit
import RecallStorage

public struct RandomHistory {
    public let folder = temporaryFolder()
    public let database: RecallDatabase
    public let engine: HashingEmbeddingEngine
    public let now: Date
    public var random: SeededGenerator
    public private(set) var pages: [Moment] = []
    private var sentences: [String] = []
    private var days = 30
    private var made = 0

    public init(
        seed: UInt64,
        modelID: String = "hashing-test",
        now: Date = Date(timeIntervalSince1970: 1_800_000_000)
    ) throws {
        self.now = now
        random = SeededGenerator(seed: seed &* 0x9E37_79B9_7F4A_7C15)
        engine = HashingEmbeddingEngine(modelID: modelID)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    }

    public func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    public func index(at date: Date? = nil) async throws {
        let time = date ?? now.addingTimeInterval(86_400)
        try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
            .indexAll(now: { time })
    }

    public static let wordLength = 10

    public mutating func newWord() -> String {
        let parts = ["ba", "ko", "mi", "ru", "ve", "zo", "ta", "ne"]
        defer { made += 1 }
        return "q" + [1, 8, 64, 512].map { parts[made / $0 % 8] }.joined() + "x"
    }

    public mutating func pick<T>(_ items: [T]) -> T {
        items[Int.random(in: 0..<items.count, using: &random)]
    }

    public mutating func chance(_ outOf: Int) -> Bool {
        Int.random(in: 0..<outOf, using: &random) == 0
    }

    public mutating func seconds(_ range: Range<Int>) -> TimeInterval {
        Double(Int.random(in: range, using: &random))
    }

    public mutating func save(_ page: Moment) throws {
        try database.moments.insert(page)
        pages.append(page)
    }
}

extension RandomHistory {
    private static let day = 86_400
    private static let words = ["ledger", "ledgers", "plan", "budget", "garden", "Zoë"]
    private static let places: [(app: String, bundleID: String, host: String?)] = [
        (app: "Notes", bundleID: "example.notes", host: nil),
        (app: "Chat", bundleID: "example.chat", host: nil),
        (app: "Browser", bundleID: "example.browser", host: "news.example"),
        (app: "Browser", bundleID: "example.browser", host: "bank.example"),
        (app: OwnApp.name, bundleID: OwnApp.bundleID, host: nil),
    ]

    private mutating func time() -> Date {
        if !pages.isEmpty, chance(4) { return pick(pages).timestamp }
        return now.addingTimeInterval(-seconds(0..<days * Self.day))
    }

    private mutating func line() -> String {
        let words = (0..<Int.random(in: 1...3, using: &random)).map { _ in pick(Self.words) }
        return (words + [newWord()]).joined(separator: " ")
    }

    private mutating func lastSeen(after start: Date) -> Date? {
        switch Int.random(in: 0..<6, using: &random) {
        case 0: start.addingTimeInterval(-seconds(1..<900))
        case 1, 2: start.addingTimeInterval(seconds(1..<900))
        default: nil
        }
    }

    private mutating func anotherView() -> Moment {
        var page = pick(pages)
        page.id = UUID()
        page.timestamp += pick([0, 20, 90, 7_200])
        page.updatedAt = lastSeen(after: page.timestamp)
        if chance(2) { page.text += "\n" + line() }
        return page
    }

    private mutating func newPage() -> Moment {
        let place = pick(Self.places)
        let start = time()
        var lines = (0..<Int.random(in: 1...5, using: &random)).map { _ in line() }
        if chance(4) { lines.append("TypeError: \(newWord()) is undefined") }
        return Moment(
            timestamp: start,
            appName: place.app,
            bundleID: place.bundleID,
            windowTitle: !pages.isEmpty && chance(4) ? pick(pages).windowTitle : newWord(),
            url: place.host.map { "https://\($0)/\(newWord())" },
            text: lines.joined(separator: "\n"),
            source: .accessibility,
            updatedAt: lastSeen(after: start)
        )
    }

    private mutating func addSpeech() throws {
        let text = !sentences.isEmpty && chance(5) ? pick(sentences) : line() + " " + line()
        sentences.append(text)
        let start = time()
        try database.transcripts.insert(
            TranscriptRecord(
                stream: pick([.mic, .system]),
                startedAt: start,
                endedAt: start.addingTimeInterval(4),
                speaker: pick(["Speaker 1", "Speaker 2", nil]),
                text: text
            )
        )
    }

    public mutating func addEchoes(_ count: Int) throws {
        for _ in 0..<count {
            let text = "ledger " + line() + " " + line()
            let start = now.addingTimeInterval(-seconds(60..<10 * Self.day))
            for (stream, delay) in [(AudioStream.mic, 0.0), (.system, pick([0, 0.5, 1]))] {
                try database.transcripts.insert(
                    TranscriptRecord(
                        stream: stream,
                        startedAt: start.addingTimeInterval(delay),
                        endedAt: start.addingTimeInterval(delay + 4),
                        speaker: stream == .mic ? "Speaker 1" : "Speaker 2",
                        text: text
                    )
                )
            }
        }
    }

    public mutating func add(_ count: Int, inLastDays days: Int = 30) throws {
        self.days = days
        for _ in 0..<count {
            if chance(3) {
                try addSpeech()
            } else {
                try save(!pages.isEmpty && chance(5) ? anotherView() : newPage())
            }
        }
    }

    public mutating func deleteSome() throws {
        let start = time()
        let ranges = [
            (start, start.addingTimeInterval(seconds(60..<Self.day))),
            (Date.distantPast, now.addingTimeInterval(-28 * Double(Self.day))),
        ]
        for (start, end) in ranges {
            try database.moments.delete(from: start, to: end)
            try database.transcripts.delete(from: start, to: end)
        }
        let left = Set(
            try database.moments.moments(from: .distantPast, to: .distantFuture).map(\.id)
        )
        pages.removeAll { !left.contains($0.id) }
    }
}
