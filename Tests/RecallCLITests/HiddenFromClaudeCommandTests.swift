import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallCLI
@testable import RecallKit
@testable import RecallServer

private struct FixedKeyStore: KeyStore, Sendable {
    let key = DatabaseKey.random()

    func readKey(named name: KeyName) throws -> Data? { key }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool { false }
}

private struct Recorded {
    let folder: URL
    let keyStore = FixedKeyStore()

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-hidden-\(UUID().uuidString)")
        let database = try RecallDatabase.open(in: folder, keyStore: keyStore)
        let config = #"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#
        try Data(config.utf8).write(to: folder.appendingPathComponent(UserSettings.fileName))
        let apps = [
            ("Notes", "com.apple.Notes", "Garden"),
            ("Vault", "com.example.Vault", "Vault keys"),
        ]
        for (app, bundleID, title) in apps {
            try database.moments.insert(
                Moment(
                    timestamp: Date().addingTimeInterval(-300),
                    appName: app,
                    bundleID: bundleID,
                    windowTitle: title,
                    text: "ledger \(title)",
                    source: .accessibility,
                    updatedAt: Date()
                )
            )
        }
    }

    func hideBoth() throws {
        let config = #"{"claudeHiddenBundleIDs":["com.example.Vault","com.apple.Notes"]}"#
        try Data(config.utf8).write(to: folder.appendingPathComponent(UserSettings.fileName))
    }
}

@Test func theSessionStartHookAndMCPLeaveOutHiddenApps() throws {
    let recorded = try Recorded()
    let queries = try #require(
        try ServerSetup.recordedQueries(
            dataDirectory: recorded.folder,
            keyStore: recorded.keyStore
        )
    )

    let context = try queries.currentContext(QueryParameters([:]))

    #expect(context.contains("Garden"))
    #expect(!context.contains("Vault"))
}

@Test func theContextCommandsFollowARuleAddedMeanwhile() throws {
    let recorded = try Recorded()
    let queries = try #require(
        try ServerSetup.recordedQueries(
            dataDirectory: recorded.folder,
            keyStore: recorded.keyStore
        )
    )

    let context = try RecallQueries.$whileAnswering.withValue({ try recorded.hideBoth() }) {
        try queries.currentContext(QueryParameters([:]))
    }

    #expect(!context.contains("Garden"))
    #expect(!context.contains("Vault"))
}

@Test func theContextCommandsGiveNoNoteWhenTheHistoryIsReplacedMeanwhile() throws {
    let recorded = try Recorded()
    let queries = try #require(
        try ServerSetup.recordedQueries(
            dataDirectory: recorded.folder,
            keyStore: recorded.keyStore
        )
    )

    let replace: @Sendable () throws -> Void = {
        let aside = recorded.folder.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: recorded.folder, to: aside)
        _ = try RecallDatabase.open(in: recorded.folder, keyStore: recorded.keyStore)
        try Data("{}".utf8)
            .write(to: recorded.folder.appendingPathComponent(UserSettings.fileName))
    }

    #expect(throws: HistoryMoved.self) {
        try RecallQueries.$whileAnswering.withValue(replace) {
            try queries.currentContext(QueryParameters([:]))
        }
    }
}

@Test func thePromptSubmitHookSaysNothingWhenARuleIsAddedMeanwhile() throws {
    let recorded = try Recorded()

    let hits = try PromptSubmitHookCommand.keywordHits(
        ["ledger"],
        dataDirectory: recorded.folder,
        keyStore: recorded.keyStore
    ) { try recorded.hideBoth() }

    #expect(hits.isEmpty)
}

@Test func thePromptSubmitHookStillAnswersWhenARecallWindowIsRecordedMeanwhile() throws {
    let recorded = try Recorded()
    func noteWindowCopy(through: Int64) throws {
        let rules = WindowCopyRules(
            rules: try WindowCopyRules.fingerprint(
                ConfigFile.load(dataDirectory: recorded.folder)
            ),
            row: 5,
            through: through,
            newest: UUID()
        )
        try JSONEncoder().encode(rules).write(to: WindowCopyRules.url(in: recorded.folder))
    }
    try noteWindowCopy(through: 6)

    let hits = try PromptSubmitHookCommand.keywordHits(
        ["ledger"],
        dataDirectory: recorded.folder,
        keyStore: recorded.keyStore
    ) { try noteWindowCopy(through: 7) }

    #expect(hits.map(\.title) == ["Garden"])
}

@Test func theSearchPageServerStillShowsHiddenApps() throws {
    let recorded = try Recorded()
    let queries = try #require(
        try ServerSetup.recordedQueries(
            dataDirectory: recorded.folder,
            keyStore: recorded.keyStore,
            hidingFromClaude: false
        )
    )

    #expect(try queries.currentContext(QueryParameters([:])).contains("Vault keys"))
}

@Test func thePromptSubmitHookLeavesOutHiddenApps() throws {
    let recorded = try Recorded()

    let hits = try PromptSubmitHookCommand.keywordHits(
        ["ledger"],
        dataDirectory: recorded.folder,
        keyStore: recorded.keyStore
    )

    #expect(hits.map(\.title) == ["Garden"])
}

@Test func recallSearchLeavesOutHiddenApps() async throws {
    let recorded = try Recorded()
    let database = try #require(
        try RecallDatabase.openForClaude(in: recorded.folder, keyStore: recorded.keyStore)
    )

    let response = try await SearchService(database: database, engine: nil).search(
        SearchRequest(query: "ledger", mode: .keyword)
    )
    let text = SearchItemFormatter.text(response)

    #expect(text.contains("Garden"))
    #expect(!text.contains("Vault"))
}
