import Foundation
import RecallCore
import RecallEmbeddings
import RecallKeychain
import RecallStorage

extension RecallDatabase {
    public static func openForClaude(
        in directory: URL,
        keyStore: KeyStore = KeychainKeyStore(),
        needsHistory: Bool = false,
        isAutomatic: Bool = false,
        upgrade: DatabaseUpgrade = .printing
    ) throws -> RecallDatabase? {
        let database = try openExisting(
            in: directory,
            keyStore: keyStore,
            needsHistory: needsHistory,
            isAutomatic: isAutomatic,
            upgrade: upgrade
        )
        return try database?.hiding(ConfigFile.load(dataDirectory: directory).claudeHidden)
    }

    package func searchForClaude(
        _ request: SearchRequest,
        in directory: URL,
        engine: (any EmbeddingEngine)?,
        unavailableReason: String
    ) async throws -> SearchResponse {
        var shared = self
        for _ in 1...SearchService.maximumReads {
            let answer = try await SearchService(
                database: shared,
                engine: engine,
                unavailableReason: unavailableReason
            ).search(request)
            let rules = try ConfigFile.load(dataDirectory: directory).claudeHidden
            guard isInPlace else { throw HistoryMoved() }
            if rules == shared.sharingRules { return answer }
            shared = shared.hiding(rules)
        }
        throw SharingRulesChanging()
    }
}

package struct HistoryMoved: Error, CustomStringConvertible {
    package init() {}

    package var description: String {
        "The Recall history this connection opened was moved, replaced or deleted. "
            + "Restart Recall and any `recall server` you started, then reconnect."
    }
}

package struct SharingRulesChanging: Error, CustomStringConvertible {
    package init() {}

    package var description: String {
        "The sharing settings kept changing during the search. Try again."
    }
}
