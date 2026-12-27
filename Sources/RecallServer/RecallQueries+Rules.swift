import RecallKit
import RecallStorage

extension RecallQueries {
    @TaskLocal static var whileAnswering: (@Sendable () throws -> Void)?

    func underCurrentRules<Answer>(_ build: (RecallQueries) throws -> Answer) throws -> Answer {
        var current = self
        for _ in 1...SearchService.maximumReads {
            let answer = Result { try build(current) }
            try Self.whileAnswering?()
            guard let fresh = try current.withRulesNow() else { return try answer.get() }
            current = fresh
        }
        throw Self.rulesKeepChanging
    }

    func withRulesNow() throws -> RecallQueries? {
        guard followsSharing else { return nil }
        guard database.isInPlace else { throw HistoryMoved() }
        let fresh = try refreshingClaudeFilter()
        guard database.isInPlace else { throw HistoryMoved() }
        return database.sharingRules.stillHolds(under: fresh.database.sharingRules) ? nil : fresh
    }

    package func followingClaudeFilter() -> RecallQueries {
        var current = self
        current.followsSharing = true
        return current
    }

    static var rulesKeepChanging: APIError {
        APIError(status: 503, code: "config", message: SharingRulesChanging().description)
    }
}
