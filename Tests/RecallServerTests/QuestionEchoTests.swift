import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private struct Told {
    let question: String
    let short: String
    let answer: String
    var title: String?
}

private let told = [
    Told(
        question: "What did I just say about the login button?",
        short: "login button",
        answer: "On the login page the blue button should say continue."
    ),
    Told(
        question: "What did I say about the CSV export?",
        short: "CSV export",
        answer: "The export to CSV takes forever with more than a hundred rows."
    ),
    Told(
        question: "What did I say about the workspace menu?",
        short: "workspace menu",
        answer: "Rename the workspace menu to teams."
    ),
    Told(
        question: "What did I say about version 1.0.10?",
        short: "version 1.0.10",
        answer: "We need to move to version 1.0.10 before the demo."
    ),
    Told(
        question: "What did I say about the billing webhook and the premium plan?",
        short: "billing webhook",
        answer: "The billing webhook retries forever when somebody cancels a premium plan."
    ),
    Told(
        question: "What is in the danger zone?",
        short: "danger zone",
        answer: "Settings\nProfile\nBilling\nDanger zone\nDelete workspace",
        title: "Acme settings"
    ),
    Told(
        question: "Which hostname is not configured?",
        short: "hostname configured",
        answer: "next build\nFailed to compile\nimage.tsx hostname is not configured under images",
        title: "build"
    ),
    Told(
        question: "What was on the Supabase page?",
        short: "Supabase",
        answer: "invites\nid email created_at role\nInsert row\nFilter\nSort",
        title: "Table Editor | Supabase"
    ),
    Told(
        question: "Which ticket was about the toast?",
        short: "toast ticket",
        answer: "ACM-482 ticket\nToast closes too early\nPriority High",
        title: "ACM-482"
    ),
    Told(
        question: "What was on the warehouse dashboard about the pallet scanner in Berlin?",
        short: "pallet scanner Berlin",
        answer: "Warehouse dashboard\nPallet scanner offline since the update in Berlin",
        title: "Warehouse"
    ),
]

private enum Seen: String, CaseIterable {
    case notAtAll, onceInTheChat, typedInSteps, withTheReply, spokenOnce, onSixtyPages
}

private struct Chat {
    let folder: URL
    let server: MCPServer
    let database: RecallDatabase
    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    init(_ one: Told, _ seen: Seen) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        server = MCPServer(
            queries: RecallQueries(
                database: database,
                searcher: ServiceSearch(database: database, engine: nil),
                control: RecordingControl(dataDirectory: folder),
                dataDirectory: folder
            )
        )
        if let title = one.title {
            try show(one.answer, app: "Safari", title: title, secondsAgo: 240)
        } else {
            try say(one.answer, secondsAgo: 240)
        }
        for index in 0..<200 {
            try show(
                "meeting status review list report draft item \(index)",
                app: "Notes",
                title: "Notes \(index)",
                secondsAgo: 600 + Double(index) * 60
            )
        }
        let above = "New chat\nToday\nRefactor the parser\nHow can I help?\n"
        switch seen {
        case .notAtAll: break
        case .onceInTheChat:
            try show(above + one.question, app: "Claude", title: "New chat", secondsAgo: 5)
        case .typedInSteps:
            let words = one.question.split(separator: " ")
            for (step, count) in [words.count / 2, words.count - 1, words.count].enumerated() {
                try show(
                    above + words.prefix(count).joined(separator: " "),
                    app: "Claude",
                    title: "New chat",
                    secondsAgo: 9 - Double(step) * 3
                )
            }
        case .spokenOnce:
            try say(one.question, secondsAgo: 20)
        case .onSixtyPages:
            for page in 0..<60 {
                try show(
                    above + one.question + "\nReply line \(page)",
                    app: "Claude",
                    title: "New chat",
                    secondsAgo: 58 - Double(page) * 0.9
                )
            }
        case .withTheReply:
            try show(
                above + one.question + "\nThinking\nSearching Recall\nYou asked: " + one.question,
                app: "Terminal",
                title: "claude",
                secondsAgo: 3
            )
        }
    }

    func say(_ text: String, secondsAgo: Double) throws {
        let time = now.addingTimeInterval(-secondsAgo)
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: time,
                endedAt: time.addingTimeInterval(5),
                speaker: "Me",
                text: text
            )
        )
    }

    func show(_ text: String, app: String, title: String, secondsAgo: Double) throws {
        try database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(-secondsAgo),
                appName: app,
                bundleID: "example." + app,
                windowTitle: title,
                text: text,
                source: .accessibility
            )
        )
    }

    func answers(_ tool: String, _ question: String) async throws -> [Int] {
        var arguments: [String: JSONValue] = ["q": .string(question)]
        if tool == "search" { arguments["limit"] = .integer(20) }
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
        ])
        let reply = try #require(await server.handle(try ServerJSON.encoder.encode(request)))
        let value = try JSONDecoder().decode(JSONValue.self, from: reply)
        let result = try #require(value.objectValue?["result"]?.objectValue)
        try #require(result["isError"] != .bool(true))
        guard case .array(let content)? = result["content"],
            let text = content.first?.objectValue?["text"]?.stringValue,
            case .array(let results)? = try JSONDecoder()
                .decode(JSONValue.self, from: Data(text.utf8)).objectValue?["results"]
        else { return [] }
        return results.compactMap { $0.objectValue?["startedAt"]?.stringValue }
            .compactMap { QueryParameters.date(from: $0) }
            .map { Int(now.timeIntervalSince($0).rounded()) }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func whetherAnAnsweredConversationStaysInTheList() async throws {
    for row in ["once", "renamedTwice", "sameBrowser", "sixtyPages"] {
        var inList = 0
        var places: [Int] = []
        for one in told {
            let chat = try Chat(one, .notAtAll)
            defer { chat.remove() }
            let mixed = one.question.split(separator: " ").reversed().joined(separator: " ")
            for page in 0..<25 {
                try chat.show(
                    "\(mixed) draft \(page)",
                    app: "App \(page)",
                    title: "Draft \(page)",
                    secondsAgo: 900 + Double(page) * 60
                )
            }
            let browser = row == "sameBrowser"
            try chat.show(
                "Team\n\(one.question)\nDana: \(one.answer)",
                app: browser ? "Safari" : "Slack",
                title: "Team",
                secondsAgo: 500
            )
            let titles =
                row == "renamedTwice"
                ? ["New chat", "A question", "Looking it up"]
                : Array(repeating: "New chat", count: row == "sixtyPages" ? 60 : 1)
            for (step, title) in titles.enumerated() {
                try chat.show(
                    "\(title)\n\(one.question)\nReply line \(step)",
                    app: browser ? "Safari" : "Claude",
                    title: title,
                    secondsAgo: Double(titles.count - step) * 0.9 + 1
                )
            }
            let found = try await chat.answers("search", one.question)
            if let place = found.firstIndex(of: 500) {
                inList += 1
                places.append(place + 1)
            }
        }
        print("ECHO TALK search \(row) inList=\(inList) of=\(told.count) places=\(places)")
    }
    print("ECHO TALK COMPLETE")
}

@Test func whereAPageThatAsksAndAnswersComes() async throws {
    let help = "How do I reset my password?"
    let dialog = "Are you sure you want to delete this workspace?"
    let pages = [
        (help, "Help center\n\(help)\nOpen Settings, choose Account and press Reset.", "Help"),
        (dialog, "Acme settings\n\(dialog)\nIt has 14 pages.\nCancel\nDelete", "Settings"),
    ]
    for (question, text, title) in pages {
        for others in ["nothing else", "a chat with the question", "a chat and two other pages"] {
            let chat = try Chat(told[0], .notAtAll)
            defer { chat.remove() }
            try chat.show(text, app: "Safari", title: title, secondsAgo: 300)
            if others != "nothing else" {
                try chat.show(
                    "New chat\n" + question,
                    app: "Claude",
                    title: "New chat",
                    secondsAgo: 5
                )
            }
            if others.contains("two") {
                try chat.show(
                    "Reset the printer password. Sure, delete the old workspace too, we want it gone",
                    app: "Notes",
                    title: "To do",
                    secondsAgo: 120
                )
                try chat.show(
                    "Password reset mail\nDelete a workspace: are they sure they want this",
                    app: "Mail",
                    title: "Inbox",
                    secondsAgo: 180
                )
            }
            for tool in ["search", "ask"] {
                let found = try await chat.answers(tool, question)
                let place = found.firstIndex(of: 300).map { String($0 + 1) } ?? "none"
                print(
                    "ECHO HELP \(tool) place=\(place) of=\(found.count) | \(others) | \(question)"
                )
            }
        }
    }
    print("ECHO HELP COMPLETE")
}

@Test func howOftenAQuestionInTheChatHidesItsAnswer() async throws {
    for tool in ["search", "ask"] {
        let asked =
            Seen.allCases.map { (seen: $0, isShort: false) }
            + [Seen.notAtAll, .onceInTheChat].map { (seen: $0, isShort: true) }
        for (seen, isShort) in asked {
            let name = (isShort ? "short-" : "") + seen.rawValue
            var first = 0
            var five = 0
            var chatFirst = 0
            var onlyChat = 0
            for one in told {
                let chat = try Chat(one, seen)
                defer { chat.remove() }
                let query = isShort ? one.short : one.question
                let found = try await chat.answers(tool, query)
                let place = found.firstIndex(of: 240)
                if place == 0 { first += 1 }
                if let place, place < 5 { five += 1 }
                if let top = found.first, top < 60 { chatFirst += 1 }
                if !found.isEmpty, found.allSatisfy({ $0 < 60 }) { onlyChat += 1 }
                print(
                    "ECHO \(tool) \(name) place=\(place.map { String($0 + 1) } ?? "none") "
                        + "of=\(found.count) top=\(found.first ?? -1)s | \(query)"
                )
            }
            print(
                "ECHO TOTAL \(tool) \(name) first=\(first) five=\(five) "
                    + "chatFirst=\(chatFirst) onlyChat=\(onlyChat) of=\(told.count)"
            )
        }
    }
    print("ECHO COMPLETE")
}
