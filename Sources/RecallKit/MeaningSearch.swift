import RecallEmbeddings
import RecallStorage

struct MeaningSearch {
    struct Match: Equatable {
        var ownerID: Int64
        var chunk: Int
        var similarity: Float
    }

    static let mostWithHideRules = 300

    let store: EmbeddingStore
    let model: String

    static func weakMatchFloor(model: String) -> Float? {
        switch model {
        case EmbeddingModel.potionBase8M.id: 0.25
        case EmbeddingModel.bgeSmallEnglish.id: 0.6
        default: nil
        }
    }

    func momentLimit(_ candidates: Int, leavingOut known: Int) -> Int {
        let wanted = candidates + known
        return store.hidesMoments
            ? max(candidates, min(wanted, Self.mostWithHideRules)) : wanted
    }

    func nearestMoments(
        to query: [Float],
        filter: VectorFilter,
        limit: Int,
        betweenPasses: () throws -> Void = {}
    ) throws -> [Match] {
        if let found = try nearestDirectly(
            .moment,
            to: query,
            filter: filter,
            limit: limit,
            betweenPasses: betweenPasses
        ) {
            return found
        }
        var matches = TopMatches(limit: limit)
        try store.forEachMomentVector(model: model, filter: filter) { stored in
            matches.consider(stored, query: query)
        }
        return matches.top()
    }

    func nearestTranscripts(to query: [Float], filter: VectorFilter, limit: Int) throws -> [Match] {
        if let found = try nearestDirectly(.transcript, to: query, filter: filter, limit: limit) {
            return found
        }
        var matches = TopMatches(limit: limit)
        try store.forEachTranscriptVector(model: model, filter: filter) { stored in
            matches.consider(stored, query: query)
        }
        return matches.top()
    }

    func nearestDirectly(
        _ kind: EmbeddedKind,
        to query: [Float],
        filter: VectorFilter,
        limit: Int,
        betweenPasses: () throws -> Void = {}
    ) throws -> [Match]? {
        guard filter == VectorFilter() else { return nil }
        guard limit > 0 else { return [] }
        let hides = kind == .moment && store.hidesMoments
        guard !hides || limit <= Self.mostWithHideRules else { return nil }
        let fewest = hides ? Self.mostWithHideRules : limit
        let wanted = kind == .moment ? max(fewest, min(fewest, 100_000) * 4 + 100) : limit
        let deletions = try store.deletions()
        var matches = TopMatches(limit: wanted)
        try store.scoreChunks(
            kind,
            model: model,
            score: { $0.count == query.count ? VectorMath.dot($0, query) : .nan },
            betweenPasses: betweenPasses,
            into: { found in
                matches.consider(
                    Match(ownerID: found.ownerID, chunk: found.chunk, similarity: found.score)
                )
            }
        )
        var found = matches.top()
        if kind == .moment {
            let all = found.count < wanted
            let searchable = try store.searchableMoments(found.map(\.ownerID))
            found = found.filter { searchable.contains($0.ownerID) }
            guard all || found.count >= fewest else { return nil }
            found = Array(found.prefix(limit))
        }
        return try store.deletions() == deletions ? found : nil
    }

    private struct TopMatches {
        let limit: Int
        private var best: [Int64: Match] = [:]
        private var cutoff: Match?

        init(limit: Int) {
            self.limit = limit
        }

        mutating func consider(_ stored: StoredVector, query: [Float]) {
            guard stored.vector.count == query.count else { return }
            let similarity = VectorMath.dot(stored.vector, query)
            consider(Match(ownerID: stored.ownerID, chunk: stored.chunk, similarity: similarity))
        }

        mutating func consider(_ match: Match) {
            guard limit > 0 else { return }
            if let cutoff, !Self.ranksBefore(match, cutoff) { return }
            guard match.similarity > best[match.ownerID]?.similarity ?? -.infinity else { return }
            best[match.ownerID] = match

            if best.count / 2 >= limit {
                let winners = top()
                cutoff = winners.last
                best.removeAll(keepingCapacity: true)
                for winner in winners {
                    best[winner.ownerID] = winner
                }
            }
        }

        private static func ranksBefore(_ left: Match, _ right: Match) -> Bool {
            left.similarity != right.similarity
                ? left.similarity > right.similarity : left.ownerID > right.ownerID
        }

        func top() -> [Match] {
            let sorted = best.values.sorted(by: Self.ranksBefore)
            return Array(sorted.prefix(limit))
        }
    }
}
