import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing
import os

@testable import RecallServer

private let made = "notReal4Tests7Only2Zq9Wm5"
private let far = String(repeating: "calm water near the old harbor ", count: 40)

private func excerpt(
    _ query: String,
    _ text: String,
    old: String = "",
    _ change: (inout PageExcerpt) -> Void = { _ in }
) -> String? {
    var excerpt = PageExcerpt(query: query)
    change(&excerpt)
    return excerpt.replacement(for: old, text: text)
}

@Test func aPageWithNothingToHideKeepsItsOldExcerpt() {
    #expect(excerpt("deploy", "notes for the deploy server", old: "old") == nil)
    #expect(excerpt("deploy", "api_key: [REDACTED:api-key] deploy", old: "old") == nil)
}

@Test func wordsInsideAMaskAreNotAFind() {
    let bare = "ghp_" + String(repeating: "Pl4cEh0ld", count: 4)
    #expect(MCPTools.outgoing(bare) == "[REDACTED:api-key]")
    let page = "\(bare)\n\(far)\nplan the monkey rotation today\n\(far)"
    for lines in [true, false] {
        let shown = excerpt("api key rotation", page) { $0.answerLines = lines }
        #expect(shown?.contains("rotation today") == true, "\(shown ?? "nil")")
    }
}

@Test func anotherLabelOnAMaskHidesNothingNew() {
    let address = "https://build.test/run?access_token=[REDACTED:api-key]&view=deploy"
    #expect(MCPTools.outgoing(address, isURL: true) != address)
    let kept = PageExcerpt(query: "deploy")
        .replacement(for: "old", text: "notes for the deploy server", url: address)
    #expect(kept == nil)
    let changed = PageExcerpt(query: "deploy").replacement(
        for: "old",
        text: "notes for the deploy server",
        url: "https://build.test/run?access_token=\(made)&view=deploy"
    )
    #expect(changed == "notes for the deploy server")
}

@Test func whatWasMaskedWhenSavedHidesNothingNew() {
    let texts = [
        "password: \(made) deploy", "PASSWORD=\"two words\" deploy", "PIN: 4321 deploy",
        "your password is hunter2Zebra deploy", "card number: 4111 1111 1111 1111 deploy",
        "curl -u builder:\(made) https://build.test/deploy", "mysql -u root -p\(made) deploy",
        "login --password \(made) deploy", "<password>\(made)</password> deploy",
        "service_api_key: \(made)\ndeploy", "Bearer \(made) deploy",
        "ghp_" + String(repeating: "Pl4cEh0ld", count: 4) + " deploy",
        "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\ndeploy",
    ]
    let addresses = [
        "https://build.test/run?access_token=\(made)&view=deploy",
        "https://build.test/run?password=hunter2&view=a%20b+c",
        "https://builder:\(made)@build.test/deploy",
        "https://build.test/go?to=https%3A%2F%2Fa.test%2F%3Ftoken%3D\(made)%26view%3Db",
        "https://build.test/run?state=\(made)\(made)#deploy",
    ]
    let redactor = Redactor()
    for text in texts {
        let saved = redactor.redact(text)
        #expect(saved != text, "\(text)")
        for page in [saved, "**deploy** " + saved, "soft\u{AD}hyphen \u{200B}" + saved] {
            #expect(excerpt("deploy", page, old: "old") == nil, "\(page)")
            let title = PageExcerpt(query: "deploy")
                .replacement(for: "old", text: "deploy", title: page)
            #expect(title == nil, "\(page)")
        }
    }
    for address in addresses {
        let saved = redactor.redactURL(address)
        #expect(saved != address, "\(address)")
        let kept = PageExcerpt(query: "deploy").replacement(for: "old", text: "deploy", url: saved)
        #expect(kept == nil, "\(saved)")
    }
}

@Test func starsBesideAnotherLabelHideNothingNew() {
    let page = "https://build.test/run?access_**token**=[REDACTED:api-key] notes to deploy"
    #expect(MCPTools.outgoingSnippet(page) != page)
    #expect(excerpt("deploy", page, old: "old") == nil)
}

@Test func aPhraseIsFoundWholeOrNotAtAll() {
    let page = "service_api_key: \(made)\ndeploy soon\n\(far)\nthe deploy-server is up\n\(far)"
    let shown = excerpt("deploy server", page) { $0.phrase = true }
    #expect(shown?.contains("deploy-server is up") == true, "\(shown ?? "nil")")
    #expect(excerpt("server deploy", page) { $0.phrase = true } == MCPTools.withheldSnippet)
}

@Test func theFoundWordStaysWholeInShortExcerpts() {
    let page = "service_api_key: \(made)\n\(far)two factor authentication, then on\n\(far)"
    for length in [78, PageExcerpt.evidence, PageExcerpt.standard] {
        let shown = excerpt("authentication", page) { $0.length = length }
        #expect(shown?.contains("authentication") == true, "\(shown ?? "nil")")
        #expect((shown?.count ?? 999) <= length + 2)
    }
}

@Test func anExcerptIsNotCutInsideAMask() {
    let keys = Array(repeating: "service_api_key:\(made)", count: 30)
    var masksBeside = 0
    for separator in [" ", ","] {
        let run = keys.joined(separator: separator)
        for gap in 0...60 {
            let page =
                run + separator + String(repeating: "x", count: gap) + separator + "deploy"
                + separator + String(repeating: "y", count: gap) + separator + run
            for length in [78, PageExcerpt.evidence, PageExcerpt.standard] {
                let shown = excerpt("deploy", page) { $0.length = length } ?? ""
                #expect(shown.contains("deploy"), "\(shown)")
                let rest = shown.replacing(/\[REDACTED:[a-z-]+\]/, with: "")
                if separator == ",", rest != shown { masksBeside += 1 }
                #expect(!rest.contains("REDACTED") && !rest.contains("["), "\(shown)")
                #expect(!rest.contains("]"), "\(shown)")
            }
        }
    }
    #expect(masksBeside > 0)
}

@Test func whatTheOldExcerptHidStaysHidden() throws {
    let line = "hunter2-Zebra invoice for the garden club, sent by post on Tuesday afternoon"
    let page = "service_api_key: \(made)\n\(far)\nPassword:\n\(line)\nnext words\n\(far)"
    let old = "Password: / \(line)"
    try #require(MCPTools.outgoing(page).contains("hunter2-Zebra"))
    try #require(!MCPTools.outgoingSnippet(old).contains("hunter2-Zebra"))
    for length in [78, PageExcerpt.evidence, PageExcerpt.standard] {
        for lines in [true, false] {
            var excerpt = PageExcerpt(query: "invoice", length: length)
            excerpt.answerLines = lines
            let shown = excerpt.replacement(for: "", shownSoFar: old, text: page) ?? ""
            #expect(!MCPTools.outgoingSnippet(shown).contains("hunter2"), "\(shown)")
            let marked = "Password: \(line)".replacing("invoice", with: "**invoice**")
            let again = excerpt.replacement(for: marked, text: page) ?? ""
            #expect(!MCPTools.outgoingSnippet(again).contains("hunter2"), "\(again)")
        }
    }
}

@Test func everyCutIsMarkedAtBothEnds() throws {
    let joined = "ab12-cd34/ef56"
    var cutInsideAWord = 0
    for length in [78, PageExcerpt.evidence, PageExcerpt.standard] {
        for size in stride(from: 0, through: 30, by: 1) {
            let run = String(repeating: joined, count: size)
            let middles = [
                "\(run)/deploy", "deploy/\(run)", "\(run)/deploy/\(run)", "\(run) deploy",
            ]
            for middle in middles {
                let page = "service_api_key: \(made)\n\(far)\n\(middle)\n\(far)"
                let flat = MCPTools.outgoing(page).split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
                let shown = try #require(excerpt("deploy", page) { $0.length = length })
                let body = shown.trimmingCharacters(in: ["…"])
                let place = try #require(flat.range(of: body), "\(shown)")
                #expect(body.contains("deploy"), "\(shown)")
                #expect(shown.hasPrefix("…") == (place.lowerBound > flat.startIndex), "\(shown)")
                #expect(shown.hasSuffix("…") == (place.upperBound < flat.endIndex), "\(shown)")
                if place.upperBound < flat.endIndex, flat[place.upperBound] != " " {
                    cutInsideAWord += 1
                }
            }
        }
    }
    #expect(cutInsideAWord > 0)
}

@Test func aShortPageHasNoMarks() {
    let page = "service_api_key: \(made)\nnotes for the deploy server"
    #expect(
        excerpt("deploy", page)
            == "service_api_key: [REDACTED:api-key] notes for the deploy server"
    )
}

@Test func hiddenShortWordsAndSignsStayHidden() throws {
    for secret in ["go-to-sea", "up & at 'em", "!?!-!?!"] {
        let line = "\(secret), deploy notes for the crew"
        let page = "\(far)\nPassword:\n\(line)\n\(far)\nservice_api_key: \(made)"
        let old = "Password: / \(line)"
        try #require(MCPTools.outgoing(page).contains(secret))
        try #require(!MCPTools.outgoingSnippet(old).contains(secret))
        for length in [40, 78] {
            let shown = try #require(
                PageExcerpt(query: "deploy", length: length)
                    .replacement(for: "", shownSoFar: old, text: page)
            )
            #expect(!MCPTools.outgoingSnippet(shown).contains(secret), "\(shown)")
        }
    }
}

@Test func shortWordsStayHiddenWhenTheMaskRanIntoTheNextLine() throws {
    for secret in ["go-to-sea tax", "my tax", "!?!-!?! tax"] {
        let last = "office notes for the crew "
        let end = " pin: 4321"
        let used = "Password: / \(secret) / \(last)\(end)".count
        let filler = String(repeating: "x", count: AnswerLines.maxCharacters - used)
        let page = "Password:\n\(secret)\n\(last)\(filler)\(end)"
        let old = try #require(AnswerLines.excerpt(of: page, for: "tax"))
        try #require(old.count == AnswerLines.maxCharacters)
        try #require(!MCPTools.outgoingSnippet(old).contains(secret))
        try #require(MCPTools.outgoing(page).contains(secret))
        var excerpt = PageExcerpt(query: "tax")
        excerpt.answerLines = true
        let shown = excerpt.replacement(for: "\(secret) **tax**", shownSoFar: old, text: page)
        #expect(shown == MCPTools.withheldSnippet, "\(shown ?? "nil")")
    }
}

@Test func aShortLineBelowAPasswordKeepsTheExcerpt() throws {
    for line in ["OK", "Log in", "-", "•"] {
        let page = "garden login password: hunter2-Zebra\n\(line)"
        let old = try #require(AnswerLines.excerpt(of: page, for: "garden"))
        try #require(!MCPTools.outgoingSnippet(old).contains("/ \(line)"))
        let shown = excerpt("garden", page, old: old) { $0.answerLines = true }
        #expect(shown == "garden login password: [REDACTED:password] / \(line)")
    }
}

@Test func aMaskInsideAHiddenPieceIsNoFind() {
    let page = "notes for the deploy crew\nservice_api_key: \(made)"
    let shown = PageExcerpt(query: "deploy")
        .replacement(for: "", shownSoFar: "curl -u bob:\(made) https://build.test", text: page)
    #expect(shown?.contains("deploy crew") == true, "\(shown ?? "nil")")
}

@Test func aMatchByMeaningStaysAtItsPiece() {
    let page =
        "service_api_key: \(made)\nthe harbor where the crew met\n\(far)\n"
        + "The boats leave from pier four\nand come back at night\n\(far)"
    for length in [78, PageExcerpt.evidence, PageExcerpt.standard] {
        let shown = excerpt(
            "where did the ferry go",
            page,
            old: "The boats leave from pier four\nand come back at ni…"
        ) { $0.length = length }
        #expect(shown?.contains("The boats leave from pier four") == true, "\(shown ?? "nil")")
    }
}

@Test func theOldExcerptLeadsBackToItsPlace() {
    let page = "service_api_key: \(made)\n\(far)\nropes and sails for sale\n\(far)"
    let shown = excerpt("yacht", page, old: "\(made)\nropes and sails for sa…")
    #expect(shown?.contains("ropes and sails for sale") == true, "\(shown ?? "nil")")
    let word = "\(made) **yacht**\nropes and sails for sale"
    #expect(excerpt("yacht", page, old: word) == MCPTools.withheldSnippet)
    #expect(excerpt("yacht", page, old: made) == MCPTools.withheldSnippet)
    #expect(excerpt("yacht", page, old: "") == MCPTools.withheldSnippet)
}

@Test func findsLeftWhenTimeIsUpLoseOnlyTheirExcerpt() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    for (index, room) in ["kitchen", "garage", "library"].enumerated() {
        try database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 3_600),
                appName: room,
                bundleID: "example.\(room)",
                windowTitle: "Notes",
                text: "\(room) board\nnotes for the deploy server",
                source: .accessibility
            )
        )
    }
    let left = OSAllocatedUnfairLock(initialState: 1)
    let read = OSAllocatedUnfairLock(initialState: 0)
    var search = ServiceSearch(database: database, engine: nil)
    search.hasExcerptTime = { _ in
        left.withLock {
            $0 -= 1
            return $0 >= 0
        }
    }
    let readLines = search.readLines
    search.readLines = {
        read.withLock { $0 += 1 }
        return readLines($0, $1, $2)
    }
    var request = SearchRequest(query: "deploy", mode: .keyword)
    request.answerLines = true
    #expect(try await search.search(request).results.count == 3)
    #expect(read.withLock { $0 } == 3)
    request.excerptLength = PageExcerpt.standard
    let results = try await search.search(request).results
    #expect(Set(results.compactMap(\.app)) == ["kitchen", "garage", "library"])
    #expect(results.first?.snippet.contains("deploy") == true)
    #expect(results.dropFirst().allSatisfy { $0.snippet == MCPTools.withheldSnippet })
    #expect(read.withLock { $0 } == 4)
}

@Test func aFindDeletedDuringTheExcerptsIsLeftOut() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for index in 0..<3 {
        try database.moments.insert(
            Moment(
                timestamp: start.addingTimeInterval(Double(index) * 3_600),
                appName: "App \(index)",
                bundleID: "example.app\(index)",
                windowTitle: "Notes",
                text: "board \(index)\nnotes for the deploy server",
                source: .accessibility
            )
        )
    }
    let asked = OSAllocatedUnfairLock(initialState: 0)
    var search = ServiceSearch(database: database, engine: nil)
    search.hasExcerptTime = { _ in
        let count = asked.withLock {
            $0 += 1
            return $0
        }
        if count == 3 {
            _ = try? database.moments.delete(
                from: start.addingTimeInterval(3_000),
                to: start.addingTimeInterval(4_000)
            )
        }
        return true
    }
    var request = SearchRequest(query: "deploy", mode: .keyword)
    request.excerptLength = PageExcerpt.standard
    let results = try await search.search(request).results
    #expect(asked.withLock { $0 } == 3)
    #expect(Set(results.compactMap(\.app)) == ["App 0", "App 2"])
    #expect(results.allSatisfy { $0.snippet.contains("deploy") })
}
