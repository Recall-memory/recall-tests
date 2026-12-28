import Foundation

struct AskQuestion: Equatable, Sendable {
    struct Term: Equatable, Sendable {
        let shown: String
        let search: String
        let pieces: [String]
        let prefix: Bool
        let weight: Double
        var exact = false
        var version = false

        func matches(_ token: String, at offset: Int) -> Bool {
            let piece = pieces[offset]
            if token == piece { return true }
            if prefix, offset == pieces.count - 1 { return token.hasPrefix(piece) }
            return version && offset == 0 && token.first == "v" && token.dropFirst() == piece
        }
    }

    struct Time: Equatable, Sendable {
        struct Day: Equatable, Sendable {
            let month: Int
            let number: Int
        }

        struct Clock: Equatable, Sendable {
            let hour: Int
            let minute: Int
            let half: Bool
        }

        let said: String
        let since: Date
        let until: Date
        var weekday: Int?
        var day: Day?
        var clock: Clock?
        var isVague = false
        var isLast = false
        var isUnsure = false
        var named: Date?

        func mentioned(in tokens: [String], text: String) -> Bool {
            if let weekday, tokens.contains(AskQuestion.weekdays[weekday]) { return true }
            if let day {
                if AskQuestion.days(in: text).contains(day) { return true }
                for index in tokens.indices.dropLast(2)
                where tokens[index].count == 4 && Int(tokens[index]) != nil
                    && Int(tokens[index + 1]) == day.month && Int(tokens[index + 2]) == day.number
                {
                    return true
                }
            }
            if let clock {
                for found in AskQuestion.clocks(in: text) where found.minute == clock.minute {
                    let definite = found.half || found.hour >= 13 || found.hour == 0
                    if clock.half && definite
                        ? found.hour == clock.hour : found.hour % 12 == clock.hour % 12
                    {
                        return true
                    }
                }
            }
            return false
        }
    }

    enum Source: String, Sendable {
        case screen, audio
    }

    enum Wording: String, CaseIterable, Sendable {
        case proposal, decision, correction, declined, undecided
    }

    struct Slot: Equatable, Sendable {
        let term: Int
        let head: Int?
        let preposition: String?
    }

    var phrases: [Term] = []
    var terms: [Term] = []
    var slots: [Slot] = []
    var unused = 0
    var time: Time?
    var source: Source?
    var negated = false
    var asksWho = false
    var asksOwnWords = false
    var wording: Set<Wording> = []
    var wantsToSee = false
    var wantsSequence = false
    var mixedMedia = false
    var isOpen = false
    var needsBothSources = false

    static let maxPhrases = 3
    static let maxTerms = 8

    init(_ text: String, now: Date, zone: TimeZone, strict: Bool = false) {
        var rest = String.UnicodeScalarView()
        var quoted: [String] = []
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if let close = Self.quotes[scalar], Self.boundary(scalars, index - 1),
                let end = scalars.indices.dropFirst(index + 1).first(where: {
                    scalars[$0] == close && Self.boundary(scalars, $0 + 1)
                })
            {
                quoted.append(String(String.UnicodeScalarView(scalars[(index + 1)..<end])))
                rest.append(" ")
                index = end + 1
                continue
            }
            rest.append(scalar)
            index += 1
        }
        for phrase in quoted {
            let pieces = Self.fold(phrase)
            guard !pieces.isEmpty, !phrases.contains(where: { $0.pieces == pieces }) else {
                continue
            }
            guard phrases.count < Self.maxPhrases else {
                unused += 1
                continue
            }
            let joined = pieces.joined(separator: " ")
            phrases.append(
                Term(shown: joined, search: joined, pieces: pieces, prefix: false, weight: 3)
            )
        }

        var words: [(raw: String, key: String, first: Bool, parted: Bool)] = []
        var shortIs = Set<Int>()
        var sentenceStart = true
        var ending: Character?
        let plain = String(rest).replacingOccurrences(of: "\u{2019}", with: "'")
        for chunk in plain.split(whereSeparator: \.isWhitespace) {
            let starts = sentenceStart
            let shortened = ending == "." && ["a m", "p m"].contains(words.last?.key)
            let parted = ending.map { ".?!".contains($0) && !shortened } ?? false
            ending = chunk.last
            sentenceStart = chunk.last.map { ".?!:;".contains($0) } ?? false
            var raw = String(chunk).trimmingCharacters(in: Self.edges)
            let isShort = raw.lowercased().hasSuffix("'s")
            if isShort { raw = String(raw.dropLast(2)) }
            let key = Self.fold(raw).joined(separator: " ")
            guard !key.isEmpty else { continue }
            if isShort { shortIs.insert(words.count) }
            words.append((raw, key, starts, parted))
        }

        let keys = words.map(\.key)
        var used = Set<Int>()
        var timed = Set<Int>()
        if let found = Self.time(
            in: keys,
            raws: words.map(\.raw),
            parted: words.map(\.parted),
            now: now,
            zone: zone,
            strict: strict
        ) {
            time = found.time
            timed = found.used
            used.formUnion(found.used)
        }
        var negatedAt: Int?
        var textual = false
        var screenNoun = false
        var spoken = false
        for (position, key) in keys.enumerated() where !used.contains(position) {
            let joined = key.hasSuffix(" t") ? String(key.dropLast(2)) + "t" : key
            if Self.negations.contains(joined) {
                negated = true
                negatedAt = position
                used.insert(position)
                continue
            }
            if ["who", "whom", "whose"].contains(key)
                || (key.hasPrefix("who ") && Self.isShortened(words[position].raw, key: key))
            {
                asksWho = true
            }
            if Self.textObjects.contains(key) { textual = true }
            if Self.screenNouns.contains(key) { screenNoun = true }
            if Self.sourceWords[key] == .audio { spoken = true }
            for (kind, set) in Self.questionWording where set.contains(key) {
                wording.insert(kind)
            }
            if let hinted = Self.sourceWords[key], negatedAt.map({ position - $0 > 3 }) ?? true {
                source = source == nil || source == hinted ? hinted : nil
            }
            if Self.stopwords.contains(key) || Self.sourceVerbs.contains(key) {
                used.insert(position)
            }
        }
        var small = Set<Int>()
        if time != nil {
            let parted = words.map(\.parted)
            let hinted = keys.indices.contains {
                !timed.contains($0) && Self.sourceWords[keys[$0]] != nil
            }
            for position in keys.indices
            where !used.contains(position)
                && Self.saysOnlyThatTimePassed(keys, parted, timed, at: position)
            {
                used.insert(position)
                if ["far", "day", "whole"].contains(keys[position]) { small.insert(position) }
                if Self.looksAtTheScreen(keys, at: position) {
                    source = !hinted || source == .screen ? .screen : nil
                }
            }
        }
        let shortened = keys.indices.filter {
            !used.contains($0) && Self.isShortened(words[$0].raw, key: keys[$0])
        }
        if !phrases.isEmpty || time != nil || used.count + shortened.count < keys.count {
            used.formUnion(shortened)
        }
        asksOwnWords = Self.asksOwnWords(keys)
        if wording.contains(.decision) { wording.insert(.correction) }
        let intent = Self.intent(
            keys,
            starts: words.map(\.first),
            timed: timed,
            textual: textual,
            heard: source == .audio
        )
        wantsToSee = intent.see
        wantsSequence = intent.sequence
        mixedMedia = wantsToSee && screenNoun && spoken

        var found: [Term] = []
        var places: [[Int]] = []
        for (position, word) in words.enumerated() where !used.contains(position) {
            let term = Self.term(word.raw, key: word.key, first: word.first)
            guard let index = found.firstIndex(where: { $0.pieces == term.pieces }) else {
                found.append(term)
                places.append([position])
                continue
            }
            let kept = found[index]
            found[index] = Term(
                shown: kept.shown,
                search: kept.search,
                pieces: kept.pieces,
                prefix: kept.prefix,
                weight: max(kept.weight, term.weight),
                exact: kept.exact || term.exact,
                version: kept.version
            )
            places[index].append(position)
        }
        if found.count > Self.maxTerms {
            let ranked = found.indices.sorted {
                let left = (found[$0].weight, found[$0].pieces.joined().count, -$0)
                let right = (found[$1].weight, found[$1].pieces.joined().count, -$1)
                return left > right
            }
            let kept = Set(ranked.prefix(Self.maxTerms))
            unused += found.count - Self.maxTerms
            places = found.indices.filter(kept.contains).map { places[$0] }
            found = found.indices.filter(kept.contains).map { found[$0] }
        }
        terms = found
        var owner: [Int: Int] = [:]
        for (index, positions) in places.enumerated() {
            for position in positions { owner[position] = index }
        }
        let starts = words.map(\.first)
        let last = phrases.isEmpty ? Self.lastThing(keys) : []
        if !last.isEmpty, places.joined().allSatisfy(last.contains) {
            if time == nil {
                time = Time(
                    said: "last thing",
                    since: now.addingTimeInterval(-AskTool.lookBack),
                    until: now,
                    isVague: true,
                    isLast: true
                )
                if source == nil, last.contains(where: { Self.looksAtTheScreen(keys, at: $0) }) {
                    source = .screen
                }
            }
            terms = []
            return
        }
        if time != nil, phrases.isEmpty,
            places.joined().allSatisfy({ Self.asksForOverview(keys, starts, at: $0) })
        {
            terms = []
            return
        }
        if time?.isUnsure == true, !isEmpty {
            self = AskQuestion(text, now: now, zone: zone, strict: true)
            return
        }
        if let time, !time.isVague, time.since < now, phrases.isEmpty,
            found.allSatisfy({ $0.weight < 1.5 })
        {
            isOpen = Self.asksOpenly(
                keys,
                words.map(\.parted),
                timed.union(small),
                shortIs: shortIs
            )
            var hinted: [(index: Int, source: Source)] = []
            for index in keys.indices where !timed.contains(index) {
                if let kind = Self.sourceWords[keys[index]] {
                    hinted.append((index, kind))
                } else if Self.looksAtTheScreen(keys, at: index) {
                    hinted.append((index, .screen))
                }
            }
            let unsearched = hinted.filter { owner[$0.index] == nil }
            let isSure =
                Set(hinted.map(\.source)).count == 1 && !unsearched.isEmpty
                && !unsearched.contains { Self.sourceNouns.contains(keys[$0.index]) }
            needsBothSources = isOpen && !isSure
        }
        for (index, positions) in places.enumerated()
        where found[index].weight == 1 && found[index].pieces.count == 1 {
            for position in positions {
                if let head = owner[position + 1], head != index, found[head].weight >= 1 {
                    slots.append(Slot(term: index, head: head, preposition: nil))
                }
                if position > 0, Self.prepositions.contains(keys[position - 1]) {
                    slots.append(Slot(term: index, head: nil, preposition: keys[position - 1]))
                }
            }
        }
    }

    private static func intent(
        _ keys: [String],
        starts: [Bool],
        timed: Set<Int>,
        textual: Bool,
        heard: Bool
    ) -> (see: Bool, sequence: Bool) {
        var pieces: [String] = []
        var opens: [Bool] = []
        var times: [Bool] = []
        for (index, key) in keys.enumerated() {
            let joined = key.hasSuffix(" t") ? String(key.dropLast(2)) + "t" : key
            for (offset, piece) in joined.split(separator: " ").enumerated() {
                pieces.append(String(piece))
                opens.append(starts[index] && offset == 0)
                times.append(timed.contains(index))
            }
        }
        func at(_ index: Int) -> String? { pieces.indices.contains(index) ? pieces[index] : nil }
        func opening(_ index: Int, _ allowed: Set<String>) -> Bool {
            var cursor = index
            while cursor > 0, !opens[cursor] {
                cursor -= 1
                guard allowed.contains(pieces[cursor]) || times[cursor] else { return false }
            }
            return true
        }
        func modifies(_ index: Int) -> Bool {
            guard let next = at(index + 1), !times[index + 1] else { return false }
            return isContent(next) && !trailing.contains(next)
        }
        let visual = pictures.union(actions).union(sequenceVerbs).union(sequenceNouns)
        let textOnly = pieces.indices.contains { index in
            let piece = pieces[index]
            if textObjects.contains(piece), at(index + 1) == "only" { return true }
            if limiters.contains(piece),
                let next = at(index + 1) == "the" ? at(index + 2) : at(index + 1),
                textObjects.contains(next)
            {
                return true
            }
            guard visual.contains(piece) else { return false }
            let ahead = (index + 1...index + 3).compactMap(at)
            if ahead.contains(where: negations.contains), ahead.contains(where: needs.contains) {
                return true
            }
            guard !modifies(index) else { return false }
            let noun = pictures.contains(piece) || sequenceNouns.contains(piece)
            var cursor = index
            func back(_ allowed: (String) -> Bool, limit: Int) {
                var taken = 0
                while taken < limit, cursor > 0, !opens[cursor], allowed(pieces[cursor - 1]) {
                    cursor -= 1
                    taken += 1
                }
            }
            if noun { back({ isContent($0) && !negations.contains($0) }, limit: 2) }
            back(determiners.union(fillers).contains, limit: 3)
            back(asking.contains, limit: 3)
            guard cursor > 0, !opens[cursor] else { return false }
            let word = pieces[cursor - 1]
            return negations.contains(word) || refusals.contains(word)
        }
        guard !textOnly else { return (false, false) }
        let fetch = leads.union(fetching).union(determiners).union(actions)
        let see = pieces.indices.contains { index in
            let piece = pieces[index]
            if actions.contains(piece) {
                guard opening(index, leads), piece == "show" || !modifies(index) else {
                    return false
                }
                return piece == "crop" || (!textual && !heard)
            }
            if piece == "zoom", let next = at(index + 1), ["in", "into", "on"].contains(next) {
                return opening(index, leads)
            }
            return pictures.contains(piece) && !modifies(index) && opening(index, fetch)
        }
        let sequence = pieces.indices.contains { index in
            let piece = pieces[index]
            if sequenceVerbs.contains(piece), !modifies(index), opening(index, leads) {
                return true
            }
            if piece == "play", at(index + 1) == "back" { return opening(index, leads) }
            return sequenceNouns.contains(piece) && !modifies(index) && opening(index, fetch)
        }
        return (see, sequence)
    }

    private static func isShortened(_ raw: String, key: String) -> Bool {
        let pieces = key.split(separator: " ").map(String.init)
        guard raw.contains("'"), pieces.count > 1, shortenable.contains(pieces[0]) else {
            return false
        }
        return pieces.dropFirst().allSatisfy(["m", "d", "ll", "re", "ve"].contains)
    }

    static func isContent(_ word: String) -> Bool {
        !stopwords.contains(word) && !wordingWords.contains(word)
            && word.contains(where: \.isLetter)
    }

    static func cased(_ text: String) -> [String] {
        text.unicodeScalars.split { !isWordPart($0) }.map { String(String.UnicodeScalarView($0)) }
    }

    private static let prepositions: Set<String> = [
        "in", "at", "for", "from", "to", "with", "about", "near", "of", "on", "by",
    ]

    var isEmpty: Bool { phrases.isEmpty && terms.isEmpty }

    var asksOnlyTime: Bool { isEmpty && time != nil }

    var asksForTime: Bool { asksOnlyTime || isOpen }

    private static func asksOpenly(
        _ keys: [String],
        _ parted: [Bool],
        _ timed: Set<Int>,
        shortIs: Set<Int>
    ) -> Bool {
        guard let first = keys.indices.first(where: { !overviewOpeners.contains(keys[$0]) }),
            !keys.indices.contains(where: { $0 > first && parted[$0] })
        else { return false }
        func key(_ index: Int) -> String? { keys.indices.contains(index) ? keys[index] : nil }
        let isJoined = ["what d", "what ve", "what re"].contains(keys[first])
        guard keys[first] == "what" || isJoined else { return false }
        var next = first + 1
        var isHelped = isJoined || shortIs.contains(first)
        while let helper = key(next), helpers.contains(helper) || helper == "is" {
            isHelped = true
            next += 1
        }
        let goesOn = key(next) == "happening" || (key(next) == "going" && key(next + 1) == "on")
        let hasSubject = key(next).map { subjects.contains($0) } ?? false
        guard isHelped, goesOn || hasSubject else { return false }
        func isTopic(_ index: Int) -> Bool {
            !timed.contains(index) && !stopwords.contains(keys[index])
        }
        let rest = keys.indices.dropFirst(next + (key(next) == "going" ? 2 : 1))
        for index in rest where ["about", "with", "for", "on", "from"].contains(keys[index]) {
            let after = keys.indices.dropFirst(index + 1)
            if timed.contains(index) {
                if let end = after.first(where: { !timed.contains($0) }), isTopic(end) {
                    return false
                }
            } else if after.contains(where: isTopic) {
                return false
            }
        }
        return true
    }

    private static func asksOwnWords(_ keys: [String]) -> Bool {
        let pieces = keys.flatMap { $0.split(separator: " ").map(String.init) }
        let between = adverbs.union(["just", "ve", "have", "already"])
        let verbs: Set<String> = ["say", "said", "saying", "mention", "mentioned"]
        for index in pieces.indices.dropFirst() where pieces[index] == "i" {
            let before = pieces[index - 1]
            guard
                ["did", "have", "had", "was", "what", "everything"].contains(before)
                    || (before == "thing" && !lastThing(keys).isEmpty
                        && ["he", "she", "they"].allSatisfy { !pieces.contains($0) })
                    || (before == "it" && index > 1 && ["was", "is"].contains(pieces[index - 2]))
            else { continue }
            let next = pieces.dropFirst(index + 1).first(where: { !between.contains($0) })
            if let next, verbs.contains(next) { return true }
        }
        return false
    }

    private static func lastThing(_ keys: [String]) -> Set<Int> {
        let verbs = justDone.union(endedVerbs).union(plainVerbs).union([
            "say", "see", "hear", "read",
        ])
        let between = helpers.union(adverbs).union(["just", "ever"])
        for index in keys.indices.dropLast(3)
        where keys[index] == "last" && keys[index + 1] == "thing"
            && subjects.contains(String(keys[index + 2].prefix { $0 != " " }))
        {
            let lead = index > 0 && keys[index - 1] == "the" ? index - 2 : index - 1
            if lead >= 0, prepositions.contains(keys[lead]) { continue }
            let next = (index + 3..<keys.count).first { !between.contains(keys[$0]) }
            let end = next ?? keys.count
            let small = (index + 3..<end).filter { adverbs.contains(keys[$0]) }
            if let next, verbs.contains(keys[next]) { return Set([index, next] + small) }
            if keys[end - 1] == "did" { return Set([index] + small) }
        }
        return []
    }

    private static let subjects: Set<String> = ["i", "we", "you", "they", "he", "she"]

    private static let plainVerbs: Set<String> = [
        "work", "talk", "discuss", "chat", "watch", "browse", "open", "visit",
    ]

    private static let readingVerbs: Set<String> = [
        "looking", "reading", "browsing", "browse", "browsed",
    ]

    private static let endedVerbs = readingVerbs.union([
        "worked", "working", "doing", "discussed", "discussing", "chatted", "chatting", "watched",
        "watching", "opened", "visited", "visiting", "typing", "writing", "busy",
    ])

    private static let helpers: Set<String> = [
        "did", "do", "have", "has", "had", "was", "were", "am", "are", "been",
    ]

    private static let askers: Set<String> = [
        "what", "which", "who", "whom", "when", "where", "why", "how",
    ]

    private static let sayingVerbs: Set<String> = [
        "say", "said", "says", "saying", "tell", "told", "mention", "mentioned", "hear", "heard",
        "think", "thinks", "thought", "ask", "asked", "know", "knows", "knew", "wrote", "texted",
        "emailed", "claimed", "noticed",
    ]

    private static let timeAsked: Set<String> = [
        "time", "day", "days", "hour", "hours", "weekday", "shift",
    ]

    private static let besideWhen = timeAsked.union([
        "long", "often", "much", "many", "late", "early",
    ])

    private struct Clause {
        let start: Int
        let hasAsker: Bool
        let asksWhen: Bool
        let asksWhat: Bool
        let retells: Bool
    }

    private static func clause(_ keys: [String], _ parted: [Bool], before person: Int) -> Clause {
        let start = keys.indices.prefix(person + 1).last { parted[$0] } ?? 0
        let found = keys[start..<person].lastIndex { askers.contains($0) }
        let retells = keys[(found ?? start)..<person].contains { sayingVerbs.contains($0) }
        guard let asker = found else {
            return Clause(
                start: start,
                hasAsker: false,
                asksWhen: false,
                asksWhat: false,
                retells: retells
            )
        }
        let isDirect = keys[(asker + 1)..<person].allSatisfy {
            helpers.contains($0) || besideASubject.contains($0) || besideWhen.contains($0)
        }
        let isWhen = ["when", "where", "why", "how"].contains(keys[asker])
        let asksWhen = (isWhen && isDirect) || timeAsked.contains(keys[asker + 1])
        return Clause(
            start: start,
            hasAsker: true,
            asksWhen: asksWhen,
            asksWhat: !isWhen && !asksWhen && !retells,
            retells: retells
        )
    }

    private static let adverbs: Set<String> = ["actually", "mostly", "mainly"]

    private static let besideASubject = adverbs.union(["just", "already", "also", "all", "really"])

    private static let overviewWords = overviewVerbs.union([
        "summarize", "summarise", "summary", "recap",
    ])

    private static func looksAtTheScreen(_ keys: [String], at position: Int) -> Bool {
        guard readingVerbs.contains(keys[position]) else { return false }
        if keys.indices.contains(position + 1),
            ["for", "to", "forward", "after"].contains(keys[position + 1])
        {
            return false
        }
        return keys[max(0, position - 3)..<position].contains { word in
            ["i", "we"].contains(word) || word.hasPrefix("i ") || word.hasPrefix("we ")
        }
    }

    private static func opensARequest(_ keys: [String], _ parted: [Bool], at position: Int) -> Bool
    {
        let after = position + 1
        guard keys.indices.contains(after) else { return false }
        if parted[after] { return position == 0 || parted[position] }
        let asks = overviewWords.contains(keys[after])
        if keys[position] == "now", asks { return true }
        guard asks || !isContent(keys[after]) else { return false }
        var cursor = position
        while cursor > 0, !parted[cursor] {
            cursor -= 1
            guard overviewOpeners.contains(keys[cursor]) else { return false }
        }
        return true
    }

    private static func saysOnlyThatTimePassed(
        _ keys: [String],
        _ parted: [Bool],
        _ timed: Set<Int>,
        at position: Int
    ) -> Bool {
        let key = keys[position]
        if ["now", "hey"].contains(key) { return opensARequest(keys, parted, at: position) }
        guard position > 0, !parted[position] else { return false }
        let previous = keys[position - 1]
        let after = position + 1
        let ends =
            !keys.indices.contains(after) || parted[after] || timed.contains(after)
            || !isContent(keys[after]) || (key == "looking" && keys[after] == "up")
        switch key {
        case "far": return previous == "so"
        case "whole": return keys.indices.contains(after) && keys[after] == "day"
        case "day": return ends && ["all", "whole"].contains(previous)
        case "up" where ["look", "looked", "looking"].contains(previous): return ends
        case _ where adverbs.contains(key):
            return subjects.contains(String(previous.prefix { $0 != " " }))
        default: break
        }
        let isUpTo = key == "up" && keys.indices.contains(after) && keys[after] == "to"
        let isAtWork = key == "work" && previous == "at"
        guard isUpTo || (ends && (plainVerbs.contains(key) || endedVerbs.contains(key))) else {
            return false
        }
        var cursor = isAtWork ? position - 2 : position - 1
        guard cursor >= 0 else { return isAtWork }
        var helped = false
        while cursor > 0, !parted[cursor],
            helpers.contains(keys[cursor]) || besideASubject.contains(keys[cursor])
        {
            helped = helped || helpers.contains(keys[cursor])
            cursor -= 1
        }
        let pieces = keys[cursor].split(separator: " ").map(String.init)
        guard let subject = pieces.first, subjects.contains(subject) else { return isAtWork }
        let isState = !isAtWork && ["work", "open", "busy"].contains(key)
        let clause = Self.clause(keys, parted, before: cursor)
        let isMine = ["i", "we"].contains(subject)
        let isPlain =
            !clause.asksWhen && !clause.retells && (isMine || clause.hasAsker)
        if isAtWork { return clause.asksWhat || isPlain }
        let leadsToATopic =
            keys.indices.contains(after) && !parted[after] && !timed.contains(after)
            && !timed.contains(after + 1)
            && (["on", "about", "with", "through"].contains(keys[after])
                || (keys[after] == "to" && !isState))
        guard plainVerbs.contains(key), !helped, pieces.count == 1 else {
            return clause.asksWhat || leadsToATopic || (!isState && isPlain)
        }
        guard cursor > 0, !parted[cursor] else { return false }
        let lead = keys[cursor - 1]
        let helper: String? =
            lead == "and"
            ? keys[max(clause.start, cursor - 4)..<cursor].last { ["did", "do"].contains($0) }
            : lead
        guard let helper, ["did", "do", "had", "have"].contains(helper) else { return false }
        return clause.asksWhat || leadsToATopic
            || (!clause.asksWhen && helper != "do" && isMine)
    }

    private static func asksForOverview(_ keys: [String], _ starts: [Bool], at position: Int)
        -> Bool
    {
        let key = keys[position]
        if ["doing", "working"].contains(key) {
            return position > 0 && ["i", "we", "been"].contains(keys[position - 1])
        }
        if ["quick", "short", "brief", "need", "want"].contains(key)
            || overviewVerbs.contains(key)
        {
            let next = keys.indices.dropFirst(position + 1).first {
                !overviewFillers.contains(keys[$0])
            }
            guard let next, ["summary", "recap"].contains(keys[next]) else { return false }
            return asksForOverview(keys, starts, at: next)
        }
        guard ["summarize", "summarise", "summary", "recap"].contains(key) else { return false }
        var index = position
        func back() -> String? {
            guard index > 0, !starts[index] else { return nil }
            index -= 1
            return keys[index]
        }
        func backPastFillers() -> String? {
            var word = back()
            while let filler = word, overviewFillers.contains(filler) { word = back() }
            return word
        }
        var word = backPastFillers()
        if let verb = word, overviewVerbs.contains(verb) { word = backPastFillers() }
        while let opener = word, overviewOpeners.contains(opener) { word = back() }
        guard let asker = word else { return true }
        if ["need", "want"].contains(asker) { return back() == "i" }
        guard ["you", "we", "i"].contains(asker), let modal = back() else { return false }
        return ["can", "could", "would", "will"].contains(modal)
    }

    private static let overviewFillers: Set<String> = [
        "a", "an", "quick", "short", "brief", "me", "us", "just", "please",
    ]

    private static let overviewOpeners: Set<String> = [
        "ok", "okay", "so", "now", "and", "hey", "then", "also",
    ]

    private static let overviewVerbs: Set<String> = [
        "give", "make", "write", "do", "show", "send", "get", "have",
    ]

    static func fold(_ text: String) -> [String] {
        let folded = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        ).lowercased()
        return folded.unicodeScalars.split { !isWordPart($0) }.map {
            String(String.UnicodeScalarView($0))
        }
    }

    static func isWordPart(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber,
            .otherNumber, .privateUse:
            return true
        default:
            return false
        }
    }

    private static func term(_ raw: String, key: String, first: Bool) -> Term {
        let pieces = key.split(separator: " ").map(String.init)
        let letters = raw.unicodeScalars.allSatisfy { $0.properties.isAlphabetic }
        let mixed = !letters && raw.unicodeScalars.contains { $0.properties.isAlphabetic }
        let identifier = mixed || pieces.count > 1 || raw.dropFirst().contains(where: \.isUppercase)
        let proper = letters && !first && raw.first?.isUppercase == true
        guard letters, !identifier, !proper else {
            let weight: Double = identifier ? 3 : proper ? 2 : 1.5
            if raw.wholeMatch(of: /[vV]?[0-9]+(\.[0-9]+)+/) != nil {
                let number = raw.drop { "vV".contains($0) }
                return Term(
                    shown: raw,
                    search: String(number),
                    pieces: number.split(separator: ".").map(String.init),
                    prefix: false,
                    weight: weight,
                    exact: true,
                    version: true
                )
            }
            return Term(
                shown: raw,
                search: raw,
                pieces: pieces,
                prefix: false,
                weight: weight,
                exact: !proper
            )
        }
        let weight: Double = wordingWords.contains(key) ? 0.5 : 1
        var stem = key
        for suffix in ["ing", "ed", "es", "s"] where stem.hasSuffix(suffix) {
            let cut = String(stem.dropLast(suffix.count))
            if cut.count >= 4, !(suffix == "s" && cut.hasSuffix("s")) {
                stem = cut
                break
            }
        }
        guard stem.count >= 4 else {
            return Term(shown: raw, search: key, pieces: [key], prefix: false, weight: weight)
        }
        return Term(shown: raw, search: stem + "*", pieces: [stem], prefix: true, weight: weight)
    }

    private static let quotes: [Unicode.Scalar: Unicode.Scalar] = [
        "\u{201C}": "\u{201D}", "\"": "\"", "\u{2018}": "\u{2019}", "`": "`",
        "\u{00AB}": "\u{00BB}", "\u{300C}": "\u{300D}",
    ]

    private static func boundary(_ scalars: [Unicode.Scalar], _ index: Int) -> Bool {
        guard scalars.indices.contains(index) else { return true }
        return !isWordPart(scalars[index])
    }

    private static let edges = CharacterSet.punctuationCharacters.union(.symbols)
        .subtracting(CharacterSet(charactersIn: "#@$%&+"))

    private struct Found {
        let time: Time
        let used: Set<Int>
    }

    static let weekdays = [
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
    ]

    private static let months = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december",
    ]

    static func month(_ word: String) -> Int? {
        guard word.count >= 3 else { return nil }
        return months.firstIndex { $0 == word || (word.count <= 4 && $0.hasPrefix(word)) }
            .map { $0 + 1 }
    }

    static func days(in text: String) -> [Time.Day] {
        var keys: [String] = []
        var raws: [String] = []
        var priced: [Bool] = []
        var ends: [Bool] = []
        for chunk in text.split(whereSeparator: \.isWhitespace) {
            let pieces = fold(String(chunk))
            guard let last = pieces.last else { continue }
            let shapes = Self.cased(String(chunk))
            let money = chunk.contains { "%$\u{20AC}\u{00A3}\u{00A5}".contains($0) }
            let scalars = Array(chunk.unicodeScalars)
            let split = scalars.indices.dropFirst().dropLast().contains {
                ".,:".unicodeScalars.contains(scalars[$0])
                    && CharacterSet.decimalDigits.contains(scalars[$0 - 1])
                    && CharacterSet.decimalDigits.contains(scalars[$0 + 1])
            }
            for (offset, piece) in pieces.enumerated() {
                keys.append(piece)
                raws.append(shapes.count == pieces.count ? shapes[offset] : piece)
                priced.append((money || split) && piece.first?.isNumber == true)
                ends.append(false)
            }
            let closing = chunk.trimmingCharacters(
                in: CharacterSet(charactersIn: "\"')]}\u{201D}\u{2019}")
            )
            let shortened = Self.month(last) != nil && !months.contains(last)
            if let mark = closing.last, ".!?".contains(mark), !shortened {
                ends[ends.count - 1] = true
            }
        }
        func joined(_ from: Int, _ to: Int) -> Bool {
            (min(from, to)..<max(from, to)).allSatisfy { !ends[$0] }
        }
        func year(_ index: Int) -> Bool {
            guard keys.indices.contains(index), keys[index].count == 4, let value = Int(keys[index])
            else { return false }
            return (1900...2200).contains(value)
        }
        var found: [Time.Day] = []
        for (index, key) in keys.enumerated() {
            guard let month = Self.month(key) else { continue }
            for other in [index + 1, index - 1, index + 2, index - 2]
            where keys.indices.contains(other) {
                if abs(other - index) == 2, !["of", "the"].contains(keys[(other + index) / 2]) {
                    continue
                }
                guard let number = dayNumber(keys[other]), !priced[other], joined(index, other)
                else { continue }
                if key == "may" || key == "march" || months[month - 1] != key {
                    let raw = raws[index]
                    let named =
                        raw.first?.isUppercase == true
                        && !raw.dropFirst().contains(where: \.isUppercase)
                    let ordinal = keys[other].last?.isLetter == true
                    let first = min(index, other)
                    let last = max(index, other)
                    let cue =
                        first > 0 && !ends[first - 1] && datePrepositions.contains(keys[first - 1])
                    let place =
                        (year(last + 1) && joined(last, last + 1))
                        || (year(first - 1) && joined(first - 1, first))
                    guard named || ordinal || cue || place else { continue }
                }
                found.append(Time.Day(month: month, number: number))
            }
        }
        return found
    }

    static func dayNumber(_ word: String) -> Int? {
        var digits = word
        for suffix in ["st", "nd", "rd", "th"] where digits.hasSuffix(suffix) {
            digits = String(digits.dropLast(2))
        }
        guard let day = Int(digits), (1...31).contains(day) else { return nil }
        return day
    }

    static func clocks(in text: String) -> [(hour: Int, minute: Int, half: Bool)] {
        let characters = Array(text.lowercased())
        func digits(from start: Int) -> Int {
            var end = start
            while end < characters.count, characters[end].isASCII, characters[end].isNumber {
                end += 1
            }
            return end - start
        }
        func half(at start: Int) -> (value: String, end: Int)? {
            var index = start
            while index < characters.count, characters[index] == " " { index += 1 }
            guard index < characters.count, characters[index] == "a" || characters[index] == "p"
            else { return nil }
            let value = characters[index] == "a" ? "am" : "pm"
            index += 1
            if index < characters.count, characters[index] == "." { index += 1 }
            guard index < characters.count, characters[index] == "m" else { return nil }
            index += 1
            if index < characters.count, characters[index] == "." { index += 1 }
            if index < characters.count, characters[index].isLetter { return nil }
            return (value, index)
        }
        var found: [(hour: Int, minute: Int, half: Bool)] = []
        var index = 0
        while index < characters.count {
            let count = digits(from: index)
            guard count > 0 else {
                index += 1
                continue
            }
            defer { index += count }
            let before = index > 0 ? characters[index - 1] : " "
            guard (1...2).contains(count), !before.isLetter, !before.isNumber,
                !":.,$\u{20AC}\u{00A3}\u{00A5}".contains(before),
                var hour = Int(String(characters[index..<(index + count)]))
            else { continue }
            var minute = 0
            var after = index + count
            var colon = false
            if after < characters.count, characters[after] == ":", digits(from: after + 1) == 2,
                let value = Int(String(characters[(after + 1)..<(after + 3)]))
            {
                minute = value
                after += 3
                colon = true
            }
            let marker = half(at: after)
            guard colon || marker != nil, minute < 60 else { continue }
            if let marker {
                guard (1...12).contains(hour) else { continue }
                hour = hour % 12 + (marker.value == "pm" ? 12 : 0)
            }
            guard hour < 24 else { continue }
            found.append((hour, minute, marker != nil))
        }
        return found
    }

    private static func clock(_ keys: [String], _ raws: [String], at index: Int)
        -> (hour: Int, minute: Int, half: Bool, used: [Int])?
    {
        let key = keys[index]
        let next = keys.indices.contains(index + 1) ? keys[index + 1] : nil
        if key == "noon" { return (12, 0, true, [index]) }
        if key == "midnight" { return (0, 0, true, [index]) }
        var parts = key.split(separator: " ").map(String.init)
        var used = [index]
        var half: String?
        if let last = parts.last, last.hasSuffix("am") || last.hasSuffix("pm") {
            half = String(last.suffix(2))
            parts[parts.count - 1] = String(last.dropLast(2))
        } else if let next, next == "am" || next == "pm" {
            half = next
            used.append(index + 1)
        }
        guard (1...2).contains(parts.count), parts.count == 1 || raws[index].contains(":"),
            parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
            var hour = Int(parts[0]), parts[0].count <= 2
        else { return nil }
        let minute = parts.count == 2 ? Int(parts[1]) ?? 99 : 0
        guard parts.count == 2 ? parts[1].count == 2 : half != nil, minute < 60 else { return nil }
        if let half {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "pm" ? 12 : 0)
        }
        guard hour < 24 else { return nil }
        return (hour, minute, half != nil, used)
    }

    private static let datePrepositions: Set<String> = [
        "on", "since", "before", "after", "by", "until", "till", "through", "from",
    ]

    private static let counts: [String: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "couple": 2, "few": 3, "eleven": 11,
        "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40,
        "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let lengthOfJustNow: TimeInterval = 300
    private static let lengthOfJustDone: TimeInterval = 900

    private static let justDone: Set<String> = [
        "said", "saw", "seen", "heard", "mentioned", "talked", "discussed", "spoke", "opened",
        "did", "done", "happened", "asked", "typed", "looked", "decided",
    ]

    private static let justDoing: Set<String> = [
        "say", "see", "hear", "mention", "talk", "discuss", "speak", "open", "do", "happen",
        "ask", "type", "look", "decide",
    ]

    private static func justNow(_ keys: [String], _ parted: [Bool])
        -> (said: [Int], length: TimeInterval)?
    {
        for index in keys.indices.dropLast() where keys[index] == "just" && !parted[index + 1] {
            let next = keys[index + 1]
            if next == "now" { return ([index, index + 1], lengthOfJustNow) }
            guard index > 0, !parted[index] else { continue }
            let start = keys.indices.prefix(index + 1).last { parted[$0] } ?? 0
            if justDone.contains(next)
                || (justDoing.contains(next) && keys[start..<index].contains("did"))
            {
                return ([index], lengthOfJustDone)
            }
        }
        return nil
    }

    private static let shortUnits: [String: TimeInterval] = [
        "minute": 60, "minutes": 60, "min": 60, "mins": 60, "hour": 3_600, "hours": 3_600,
        "half hour": 1_800,
    ]

    private static let longUnits: [String: TimeInterval] = ["days": 86_400, "weeks": 604_800]

    private static let within: Set<String> = ["in", "within", "during", "over", "for", "from"]

    private static let beforeLately = within.union(["the", "my", "our"])
    private static let articles: Set<String> = ["the", "a", "an", "my", "our", "these"]
    private static let besideATime: Set<String> = ["during", "within", "around"]

    private static func asksForSummary(
        _ keys: [String],
        _ parted: [Bool],
        before index: Int
    ) -> Bool {
        var position = index - 1
        while position > 0, ["of", "for", "the"].contains(keys[position]) { position -= 1 }
        return position >= 0 && !parted[(position + 1)...index].contains(true)
            && ["summarize", "summarise", "summary", "recap"].contains(keys[position])
            && asksForOverview(keys, parted, at: position)
    }

    private static func wordsBeside(_ said: [Int], _ keys: [String], _ parted: [Bool]) -> [Int] {
        said.compactMap { start in
            var lead = start - 1
            guard lead >= 0, !said.contains(lead), !parted[start] else { return nil }
            if lead > 0, articles.contains(keys[lead]), !parted[lead] { lead -= 1 }
            let isLast = keys[lead] == "last" && said.contains { keys[$0] == "ago" }
            return besideATime.contains(keys[lead]) || isLast ? lead : nil
        }
    }

    private static let andAHalf = ["and", "a", "half"]

    private static func quantity(_ words: ArraySlice<String>, of unit: String) -> Double? {
        let said = words.joined(separator: " ")
        switch said {
        case "half", "half a", "half an": return unit.hasPrefix("hour") ? 0.5 : nil
        case "couple of": return 2
        default: break
        }
        if let number = Int(said) ?? counts[said] { return Double(number) }
        if words.count == 4, Array(words.suffix(3)) == andAHalf, let first = words.first {
            return (Int(first) ?? counts[first]).map { Double($0) + 0.5 }
        }
        let pair = said.split(separator: " ").map(String.init)
        guard pair.count == 2, !["a", "an", "few", "couple"].contains(pair[1]),
            let tens = counts[pair[0]], tens >= 20, let ones = counts[pair[1]], ones < 10
        else { return nil }
        return Double(tens + ones)
    }

    private static func ago(_ keys: [String], _ parted: [Bool], at index: Int)
        -> (first: Int, unit: String, amount: Double)?
    {
        let halved = index >= 5 && Array(keys[index - 3..<index]) == andAHalf
        let end = halved ? index - 4 : index - 1
        func start(before unit: Int) -> Int? {
            [unit - 4, unit - 2, unit - 1].first {
                $0 >= 0 && quantity(keys[$0..<unit], of: keys[unit]) != nil
            }
        }
        guard end >= 1, let first = start(before: end),
            let amount = quantity(keys[first..<end], of: keys[end]),
            !halved || amount.rounded() == amount
        else { return nil }
        var before = first - 1
        if before >= 0, ["a", "an"].contains(keys[before]) { before -= 1 }
        if before >= 0, keys[before] == "and" {
            if keys[first] == "half" { return nil }
            before -= 1
        }
        if before >= 0, !(before + 1...index).contains(where: { parted[$0] }),
            ["hundred", "thousand"].contains(keys[before])
                || (shortUnits[keys[before]] != nil && start(before: before) != nil)
        {
            return nil
        }
        return (first, keys[end], halved ? amount + 0.5 : amount)
    }

    private static func lately(
        _ keys: [String],
        _ raws: [String],
        _ parted: [Bool],
        at index: Int
    ) -> (said: [Int], length: TimeInterval, inDays: Bool, isUnsure: Bool)? {
        guard ["last", "past", "previous"].contains(keys[index]),
            let end = (index + 1...index + 5).first(where: {
                keys.indices.contains($0)
                    && (shortUnits[keys[$0]] != nil || longUnits[keys[$0]] != nil)
            }), let unit = shortUnits[keys[end]] ?? longUnits[keys[end]]
        else { return nil }
        let inDays = longUnits[keys[end]] != nil
        func key(_ position: Int) -> String? {
            keys.indices.contains(position) ? keys[position] : nil
        }
        let wholeHalf = keys[end] == "half hour"
        let bare = end == index + 1 && !wholeHalf
        var last = end
        var amount = 1.0
        if end > index + 1 {
            guard !wholeHalf, let given = quantity(keys[index + 1..<end], of: keys[end]),
                given > 0, given <= 10_000,
                !raws[index + 1].contains(where: { "%$\u{20AC}\u{00A3}\u{00A5}".contains($0) })
            else { return nil }
            amount = given
        }
        if !wholeHalf, (1...3).compactMap({ key(end + $0) }) == andAHalf {
            guard amount.rounded() == amount else { return nil }
            amount += 0.5
            last = end + 3
        } else if bare, key(end + 1) == "or", key(end + 2) == "two" {
            amount = 2
            last = end + 2
        }
        guard !(index + 1...last).contains(where: { parted[$0] }) else { return nil }
        let next = keys.indices.contains(last + 1) && !parted[last + 1] ? keys[last + 1] : nil
        guard next != "of", next != "before", next != "ago" else { return nil }
        if next != nil {
            let more = next == "and" ? last + 2 : last + 1
            if key(more) == "half" { return nil }
            for stop in more + 1...more + 4 {
                if let unit = key(stop), shortUnits[unit] != nil || longUnits[unit] != nil,
                    quantity(keys[more..<stop], of: unit) != nil
                {
                    return nil
                }
            }
        }
        let modifies = next.map { isContent($0) && !sourceVerbs.contains($0) } ?? false
        let before = index > 0 && !parted[index] ? keys[index - 1] : nil
        let summarized = asksForSummary(keys, parted, before: index)
        if bare {
            let lead = before == "the" && index > 1 ? keys[index - 2] : before
            let inside = summarized || lead.map(within.contains) ?? false
            guard keys[end] == "hour" ? inside || !modifies : inside && !modifies,
                !keys[end].hasSuffix("s")
            else { return nil }
        } else {
            let isPast =
                before == "these"
                && (keys[index] != "last" || ["few", "couple"].contains(keys[index + 1]))
            guard summarized || isPast || before.map(beforeLately.contains) ?? true,
                !modifies || keys[end].hasSuffix("s")
            else { return nil }
        }
        let hasArticle = before == "the" || before == "these"
        let lead = hasArticle ? (index > 1 && !parted[index - 1] ? keys[index - 2] : nil) : before
        let isUnsure =
            inDays && !summarized
            && !(lead.map { ["in", "within", "during", "over"].contains($0) } ?? true)
        return (Array(index...last), amount * unit, inDays, isUnsure)
    }

    private struct Between {
        let used: [Int]
        let from: Int
        let to: Int
        let isFrom: Bool
    }

    private static func partHours(_ word: String) -> (from: Int, to: Int)? {
        switch word {
        case "morning": (0, 12)
        case "afternoon": (12, 17)
        case "evening": (17, 24)
        case "night": (17, 30)
        default: nil
        }
    }

    private static func between(_ given: [String], _ raws: [String], _ parted: [Bool]) -> Between? {
        let keys = given.map { ["a m": "am", "p m": "pm"][$0] ?? $0 }
        let joining: [String: Set<String>] = ["between": ["and"], "from": ["to", "until", "till"]]
        for index in keys.indices {
            guard let joints = joining[keys[index]],
                let joint = (index + 2...index + 3).first(where: {
                    keys.indices.contains($0) && joints.contains(keys[$0])
                }), keys.indices.contains(joint + 1),
                let last = clock(keys, raws, at: joint + 1), let end = last.used.max(),
                last.half || last.hour > 12,
                !(index + 1...end).contains(where: { parted[$0] })
            else { continue }
            let end24 = last.hour * 60 + last.minute
            let to = end24 == 0 ? 1_440 : end24
            var from: Int
            var isSettled = false
            if let first = clock(keys, raws, at: index + 1) {
                guard first.used.max() == joint - 1 else { continue }
                from = first.hour * 60 + first.minute
                isSettled = first.half || first.hour > 12 || !last.half
            } else {
                guard joint == index + 2, raws[index + 1].allSatisfy(\.isNumber),
                    let hour = Int(keys[index + 1]), (1...12).contains(hour)
                else { continue }
                from = hour * 60
            }
            if !isSettled {
                from = from % 720 + (to >= 720 ? 720 : 0)
                if from >= to { from = (from + 720) % 1_440 }
            }
            guard from < to || (from >= 720 && to <= 360) || (from >= 1_080 && to <= 720) else {
                continue
            }
            return Between(
                used: Array(index...end),
                from: from,
                to: to,
                isFrom: keys[index] == "from"
            )
        }
        return nil
    }

    private static func time(
        in keys: [String],
        raws: [String],
        parted: [Bool],
        now: Date,
        zone: TimeZone,
        strict: Bool
    ) -> Found? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, from start: Date = today) -> Date {
            calendar.date(byAdding: .day, value: offset, to: start) ?? start
        }
        func hour(_ value: Int, of start: Date) -> Date {
            calendar.date(bySettingHour: value, minute: 0, second: 0, of: start) ?? start
        }
        func year(at position: Int) -> Int? {
            guard keys.indices.contains(position), keys[position].count == 4,
                let value = Int(keys[position]), (1900...2200).contains(value)
            else { return nil }
            return value
        }
        func date(_ year: Int, _ month: Int, _ number: Int) -> Date? {
            guard
                let start = calendar.date(
                    from: DateComponents(year: year, month: month, day: number)
                ),
                calendar.component(.year, from: start) == year,
                calendar.component(.month, from: start) == month,
                calendar.component(.day, from: start) == number
            else { return nil }
            return start
        }
        var window: (said: [Int], since: Date, until: Date)?
        var dayLevel = false
        var dayPart = false
        var goesBack = false
        let hourNamed =
            keys.indices.contains { clock(keys, raws, at: $0) != nil }
            || between(keys, raws, parted) != nil
        let early = now < hour(hourNamed ? 6 : 4, of: today)
        let evening =
            early
            ? (since: hour(17, of: day(-1)), until: hour(6, of: today))
            : (since: hour(17, of: today), until: day(1))
        var coarse = false
        var short = false
        var isUnsure = false
        var weekdayAsked: Int?
        var named: Date?
        var dayAsked: Time.Day?
        for (index, key) in keys.enumerated() where window == nil {
            let next = keys.indices.contains(index + 1) ? keys[index + 1] : nil
            let previous = index > 0 ? keys[index - 1] : nil
            let after = keys.indices.contains(index + 2) ? keys[index + 2] : nil
            if key == "day", next == "before", after == "yesterday" {
                window = ([index, index + 1, index + 2], day(-2), day(-1))
                dayLevel = true
                break
            }
            if let recent = lately(keys, raws, parted, at: index), !(strict && recent.isUnsure) {
                let start =
                    recent.inDays
                    ? day(-Int((recent.length / 86_400).rounded(.up)))
                    : now.addingTimeInterval(-recent.length)
                window = (recent.said, start, now)
                coarse = recent.inDays
                short = !recent.inDays
                isUnsure = recent.isUnsure
                break
            }
            switch (key, next) {
            case ("today", _):
                window = ([index], today, day(1))
                dayLevel = true
            case ("yesterday", _):
                window = ([index], day(-1), today)
                dayLevel = true
            case ("tonight", _):
                window = ([index], evening.since, evening.until)
                dayPart = true
            case ("last", "night"):
                window = ([index, index + 1], hour(17, of: day(-1)), hour(6, of: today))
                dayPart = true
                goesBack = true
            case ("this", "morning"), ("earlier", "morning"):
                window = ([index, index + 1], today, hour(12, of: today))
                dayPart = true
                goesBack = early
            case ("this", "afternoon"):
                let named = early ? day(-1) : today
                window = ([index, index + 1], hour(12, of: named), hour(17, of: named))
                dayPart = true
            case ("this", "evening"):
                window = ([index, index + 1], evening.since, evening.until)
                dayPart = true
            case ("earlier", "today"):
                window = ([index, index + 1], today, now)
            case ("this", "week"):
                let start = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? day(-7)
                window = ([index, index + 1], start, day(1))
                coarse = true
            case ("last", "week"), ("past", "week"):
                window = ([index, index + 1], day(-7), today)
                coarse = true
            default:
                break
            }
            if window != nil { break }
            if let weekday = weekdays.firstIndex(of: key) {
                let current = calendar.component(.weekday, from: now) - 1
                var back = (current - weekday + 7) % 7
                if back == 0, previous == "last" { back = 7 }
                let start = day(-back)
                let said = previous == "last" || previous == "on" ? [index - 1, index] : [index]
                window = (said, start, day(1, from: start))
                dayLevel = true
                weekdayAsked = weekday
            } else if key == "ago", let (first, unit, amount) = ago(keys, parted, at: index) {
                let said = Array(first...index)
                let span: TimeInterval
                switch unit {
                case "minute", "minutes", "min", "mins": span = 60
                case "hour", "hours": span = 3_600
                case "week", "weeks":
                    span = 7 * 86_400
                    coarse = true
                case "day", "days":
                    guard let days = Int(exactly: amount) else { continue }
                    let start = day(-days)
                    window = (said, start, day(1, from: start))
                    dayLevel = true
                    continue
                default: continue
                }
                let middle = now.addingTimeInterval(-amount * span)
                let margin = max(amount == 0.5 ? span / 2 : span, amount * span / 2)
                window = (
                    said, middle.addingTimeInterval(-margin), middle.addingTimeInterval(margin)
                )
                named = middle
                short = !coarse
            } else if let date = isoDay(key, calendar) {
                window = ([index], date, day(1, from: date))
                dayLevel = true
                dayAsked = Time.Day(
                    month: calendar.component(.month, from: date),
                    number: calendar.component(.day, from: date)
                )
            } else if let month = month(key) {
                var said: [Int] = []
                var dayIndex: Int?
                var places: [Int] = []
                if let next, dayNumber(next) != nil {
                    dayIndex = index + 1
                    said = [index, index + 1]
                    places = [index + 2, index - 1]
                } else if let previous, dayNumber(previous) != nil {
                    dayIndex = index - 1
                    said = [index - 1, index]
                    places = [index + 1, index - 2]
                }
                guard let dayIndex, let number = dayNumber(keys[dayIndex]),
                    !raws[dayIndex].contains(where: { "%$\u{20AC}\u{00A3}\u{00A5}".contains($0) })
                else { continue }
                let place = places.first { year(at: $0) != nil }
                if key == "may" || key == "march" || months[month - 1] != key {
                    let raw = raws[index]
                    let named =
                        raw.first?.isUppercase == true
                        && !raw.dropFirst().contains(where: \.isUppercase)
                    let ordinal = keys[dayIndex].last?.isLetter == true
                    let lead = (said.min() ?? 0) - 1
                    let cue = keys.indices.contains(lead) && datePrepositions.contains(keys[lead])
                    guard named || ordinal || cue || place != nil else { continue }
                }
                if let place, let stated = year(at: place) {
                    guard let start = date(stated, month, number) else { continue }
                    window = (said + [place], start, day(1, from: start))
                    dayLevel = true
                    dayAsked = Time.Day(month: month, number: number)
                    continue
                }
                let current = calendar.component(.year, from: now)
                for candidate in [current, current - 1] {
                    guard let start = date(candidate, month, number), start <= now else { continue }
                    window = (said, start, day(1, from: start))
                    dayLevel = true
                    dayAsked = Time.Day(month: month, number: number)
                    break
                }
            }
        }
        func instant(_ minutes: Int, of start: Date) -> Date {
            calendar.date(
                bySettingHour: minutes / 60 % 24,
                minute: minutes % 60,
                second: 0,
                of: start
            ) ?? start
        }
        func distance(
            _ moment: Date,
            to part: (said: [Int], since: Date, until: Date)
        ) -> TimeInterval {
            moment < part.until
                ? max(part.since.timeIntervalSince(moment), 0)
                : moment.timeIntervalSince(part.until) + 1
        }
        var part = dayPart ? window : nil
        if dayLevel, let named = window, let first = named.said.min(), let end = named.said.max() {
            func isPart(_ index: Int, after words: [String]) -> Bool {
                let start = index - words.count
                return start >= 0 && keys.indices.contains(index) && partHours(keys[index]) != nil
                    && Array(keys[start..<index]) == words
                    && !(start...index).dropFirst(index < first ? 1 : 0).contains { parted[$0] }
            }
            var used: [Int] = []
            var place: Int?
            if isPart(end + 1, after: []) {
                place = end + 1
            } else if isPart(end + 3, after: ["in", "the"]) {
                place = end + 3
            } else if isPart(end + 2, after: ["at"]) {
                place = end + 2
            } else if first >= 3, isPart(first - 1, after: ["in", "the"]), !parted[first] {
                used = Array(first - 3..<first)
                place = first - 1
            }
            if let place, var hours = partHours(keys[place]) {
                if place > end {
                    var last = place
                    while keys.indices.contains(last + 2), keys[last + 1] == "and",
                        !parted[last + 1], !parted[last + 2],
                        let more = partHours(keys[last + 2]), more.from >= hours.to
                    {
                        hours.to = more.to
                        last += 2
                    }
                    used = Array(end + 1...last)
                }
                part = (
                    named.said + used,
                    hour(hours.from, of: named.since),
                    hours.to < 24
                        ? hour(hours.to, of: named.since)
                        : hour(hours.to - 24, of: day(1, from: named.since))
                )
            }
        }
        var extra: [Int] = []
        var clockAt: (hour: Int, minute: Int, half: Bool, used: [Int])?
        let range = between(keys, raws, parted).flatMap { range in
            range.used.contains(where: { window?.said.contains($0) ?? false }) ? nil : range
        }
        let place = part ?? window
        let topicFirst =
            range.map { range in
                let timed = Set((place?.said ?? []) + range.used)
                return keys.indices.prefix(range.used.first ?? 0).contains { index in
                    let stays =
                        range.isFrom ? !stopwords.contains(keys[index]) : isContent(keys[index])
                    return stays && !timed.contains(index) && !sourceVerbs.contains(keys[index])
                        && !saysOnlyThatTimePassed(keys, parted, timed, at: index)
                }
            } ?? false
        if let range, !coarse, !short,
            !(strict && topicFirst && (range.isFrom || place == nil))
        {
            var start = place.map { calendar.startOfDay(for: $0.since) } ?? today
            if let part {
                let next = day(1, from: start)
                if distance(instant(range.from, of: next), to: part)
                    < distance(instant(range.from, of: start), to: part)
                {
                    start = next
                }
            }
            while place == nil || goesBack, instant(range.from, of: start) > now {
                start = day(-1, from: start)
            }
            window = (
                (place?.said ?? []) + range.used,
                instant(range.from, of: start),
                instant(
                    range.to,
                    of: range.from < range.to && range.to < 1_440 ? start : day(1, from: start)
                )
            )
            isUnsure = topicFirst && (range.isFrom || place == nil)
            part = nil
            dayLevel = false
            dayPart = false
        } else if let range, coarse || short {
            if !(strict && topicFirst) {
                extra = range.used
                isUnsure = isUnsure || topicFirst
            }
        } else {
            for index in keys.indices
            where clockAt == nil && !(window?.said.contains(index) ?? false) {
                clockAt = clock(keys, raws, at: index)
            }
        }
        func namesAThing(_ used: [Int]) -> Bool {
            guard let next = used.max().map({ $0 + 1 }), keys.indices.contains(next) else {
                return false
            }
            return !parted[next] && !(window?.said.contains(next) ?? false)
                && isContent(keys[next])
        }
        if let found = clockAt, let named = window, short || coarse {
            let hours =
                found.half || !(1...12).contains(found.hour)
                ? [found.hour] : [found.hour % 12, found.hour % 12 + 12]
            let isInside = hours.contains { hour in
                [today, day(-1)].contains { start in
                    distance(instant(hour * 60 + found.minute, of: start), to: named) == 0
                }
            }
            if !namesAThing(found.used), coarse || isInside { extra = found.used }
            clockAt = nil
        }
        var isVague = false
        if window == nil, let just = justNow(keys, parted),
            clockAt.map({ found in
                namesAThing(found.used)
                    || keys.indices.contains {
                        keys[$0] == "about" && $0 > (just.said.min() ?? 0)
                            && $0 < (found.used.min() ?? 0)
                    }
            }) ?? true
        {
            clockAt = nil
            window = (just.said, now.addingTimeInterval(-just.length), now)
            isVague = true
        }
        if dayLevel, clockAt == nil, let part, part.since <= now { window = part }
        func beside(
            _ given: (hour: Int, minute: Int, half: Bool, used: [Int]),
            _ part: (said: [Int], since: Date, until: Date),
            goesBack: Bool
        ) -> (said: [Int], since: Date, until: Date, named: Date?)? {
            var clock = given
            if let end = clock.used.max(), keys.indices.contains(end + 1), !clock.half,
                (1...12).contains(clock.hour), ["a m", "p m"].contains(keys[end + 1])
            {
                clock.hour = clock.hour % 12 + (keys[end + 1] == "p m" ? 12 : 0)
                clock.half = true
                clock.used.append(end + 1)
            }
            guard let first = clock.used.min(), let last = clock.used.max(),
                let start = part.said.min(), let end = part.said.max()
            else { return nil }
            let between =
                first > end ? Array(end + 1..<first) : Array(last + 1..<max(start, last + 1))
            let joining: Set<String> =
                first > end ? ["at", "around", "about"] : dayPart ? [] : ["on"]
            let next = keys.indices.contains(last + 1) ? keys[last + 1] : ""
            let follows = first > end ? end + 1...first : last + 1...max(start, last + 1)
            guard !follows.contains(where: { parted[$0] }),
                between.allSatisfy({ joining.contains(keys[$0]) }),
                first < start || !["this", "today", "yesterday", "tomorrow"].contains(next)
            else { return nil }
            let settled = clock.half || !(1...12).contains(clock.hour)
            let hours = settled ? [clock.hour] : [clock.hour % 12, clock.hour % 12 + 12]
            let midnight = calendar.startOfDay(for: part.since)
            let moments = [0, 1].flatMap { offset in
                hours.compactMap {
                    calendar.date(
                        bySettingHour: $0,
                        minute: clock.minute,
                        second: 0,
                        of: day(offset, from: midnight)
                    )
                }
            }.sorted { distance($0, to: part) < distance($1, to: part) }
            let around = keys.indices.contains(first - 1) && keys[first - 1] == "around"
            let said = part.said + clock.used + (around ? [first - 1] : [])
            let whole = (said, part.since, part.until, Date?.none)
            guard var moment = moments.first else { return nil }
            let nearest: TimeInterval = moment < part.until ? 3_600 : 7_201
            guard distance(moment, to: part) <= nearest else { return settled ? nil : whole }
            if distance(moment, to: part) == distance(moments[1], to: part) { return whole }
            while moment > now, goesBack { moment = day(-1, from: moment) }
            guard moment <= now else { return whole }
            return (
                said, moment.addingTimeInterval(-3_600), moment.addingTimeInterval(3_600), moment
            )
        }
        var clockAsked: Time.Clock?
        if let near = clockAt.flatMap({ found in
            part.flatMap { beside(found, $0, goesBack: goesBack) }
        }) {
            window = (near.said, near.since, near.until)
            named = near.named
        } else if let clockAt {
            if window == nil {
                clockAsked = Time.Clock(
                    hour: clockAt.hour,
                    minute: clockAt.minute,
                    half: clockAt.half
                )
            }
            let base = dayLevel ? window?.since ?? today : today
            var moment =
                calendar.date(
                    bySettingHour: clockAt.hour,
                    minute: clockAt.minute,
                    second: 0,
                    of: base
                ) ?? base
            if !dayLevel, moment > now { moment = day(-1, from: moment) }
            let said = (dayLevel ? window?.said ?? [] : []) + clockAt.used
            window = (said, moment.addingTimeInterval(-3_600), moment.addingTimeInterval(3_600))
            named = moment
        }
        if let given = window, let first = given.said.min(), !isVague,
            (named ?? given.since) < now
        {
            let lead = keys[..<first].lastIndex { !["the", "about", "around"].contains($0) }
            if let lead, keys[lead] == "since", !parted[(lead + 1)...first].contains(true) {
                window = (Array(lead..<first) + given.said, named ?? given.since, now)
                named = nil
                weekdayAsked = nil
                dayAsked = nil
                clockAsked = nil
            }
        }
        guard let window else { return nil }
        let words = window.said.sorted().map { keys[$0] }.joined(separator: " ")
        extra += wordsBeside(window.said + extra, keys, parted)
        let containsNow = window.since <= now && now < window.until
        let until =
            containsNow ? max(now, window.since.addingTimeInterval(1)) : window.until
        return Found(
            time: Time(
                said: words,
                since: window.since,
                until: until,
                weekday: weekdayAsked,
                day: dayAsked,
                clock: clockAsked,
                isVague: isVague,
                isUnsure: isUnsure,
                named: named
            ),
            used: Set(window.said + extra)
        )
    }

    private static func isoDay(_ key: String, _ calendar: Calendar) -> Date? {
        let parts = key.split(separator: " ")
        guard parts.count == 3, parts[0].count == 4, parts[1].count <= 2, parts[2].count <= 2,
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
            calendar.component(.month, from: date) == month,
            calendar.component(.day, from: date) == day
        else { return nil }
        return date
    }

    private static let negations: Set<String> = [
        "not", "no", "never", "without", "none", "nothing", "neither", "nor", "isnt", "didnt",
        "wasnt", "dont", "doesnt", "havent", "hasnt", "werent", "cant", "couldnt", "wont",
        "wouldnt", "shouldnt", "arent", "hadnt", "aint", "nobody", "nowhere",
    ]

    private static let pictures: Set<String> = [
        "screenshot", "screenshots", "image", "images", "picture", "pictures", "photo", "photos",
    ]

    private static let actions: Set<String> = ["show", "compare", "crop"]

    private static let leads: Set<String> = [
        "please", "can", "could", "would", "will", "you", "i", "me", "us", "let", "lets", "s",
        "help", "want", "wanna", "to", "like", "d", "need", "now", "just", "also", "ok", "okay",
        "so", "then", "and", "hey", "kindly",
    ]

    private static let fetching: Set<String> = [
        "get", "give", "find", "pull", "up", "open", "send", "fetch", "grab", "bring", "display",
        "view", "share", "include", "attach", "add",
    ]

    private static let determiners: Set<String> = [
        "the", "a", "an", "that", "this", "those", "these", "my", "our", "any", "some",
    ]

    private static let trailing: Set<String> = [
        "showing", "shows", "displaying", "again", "please", "needed", "necessary", "required",
        "wanted",
    ]

    private static let needs: Set<String> = ["needed", "necessary", "required", "wanted"]

    private static let fillers: Set<String> = ["any", "more", "extra"]

    private static let asking: Set<String> = [
        "need", "needs", "want", "wants", "for", "send", "give", "include", "attach", "show",
        "me", "us", "as", "to",
    ]

    private static let refusals: Set<String> = ["skip", "omit", "exclude"]

    private static let limiters: Set<String> = ["only", "just", "plain"]

    private static let textObjects: Set<String> = [
        "words", "text", "transcript", "transcripts", "quote", "quotes", "wording",
    ]

    private static let screenNouns: Set<String> = [
        "screen", "screens", "screenshot", "screenshots", "window", "page", "tab", "slide",
    ]

    private static let sequenceVerbs: Set<String> = ["replay", "rewatch", "rewind"]

    private static let sequenceNouns: Set<String> = ["replay", "playback"]

    private static let sourceWords: [String: Source] = [
        "said": .audio, "say": .audio, "says": .audio, "saying": .audio, "told": .audio,
        "mentioned": .audio, "mention": .audio, "heard": .audio, "hear": .audio, "spoke": .audio,
        "speak": .audio, "spoken": .audio, "talked": .audio, "talk": .audio, "talking": .audio,
        "call": .audio, "meeting": .audio, "voice": .audio, "speech": .audio, "transcript": .audio,
        "play": .audio, "listen": .audio, "audio": .audio,
        "saw": .screen, "seen": .screen, "screen": .screen, "page": .screen, "window": .screen,
        "tab": .screen, "website": .screen, "site": .screen, "typed": .screen, "read": .screen,
        "email": .screen, "document": .screen, "doc": .screen, "slide": .screen,
    ]

    private static let sourceNouns: Set<String> = [
        "screen", "page", "window", "tab", "website", "site", "voice", "speech", "audio",
        "transcript",
    ]

    private static let sourceVerbs: Set<String> = [
        "said", "say", "says", "saying", "told", "mentioned", "mention", "heard", "hear", "spoke",
        "speak", "spoken", "talked", "talking", "listen", "play", "saw", "seen", "see", "look",
        "looked", "show", "typed", "read", "screen", "page", "window", "tab", "website", "site",
        "transcript", "speech", "voice", "audio", "screenshot", "image", "picture",
    ]

    private static let questionWording: [(Wording, Set<String>)] = [
        (
            .proposal,
            [
                "propose", "proposed", "proposal", "suggest", "suggested", "suggestion",
                "recommend", "recommended", "recommendation", "draft", "idea", "pitch", "pitched",
            ]
        ),
        (
            .decision,
            [
                "decide", "decided", "decision", "agree", "agreed", "agreement", "approve",
                "approved", "approval", "final", "finally", "choose", "chose", "chosen", "settle",
                "settled", "confirm", "confirmed", "pick", "picked",
            ]
        ),
        (
            .correction,
            [
                "corrected", "correction", "revised", "revision", "updated", "latest", "changed",
                "replaced", "superseded",
            ]
        ),
        (.declined, ["rejected", "declined", "vetoed", "refused"]),
        (.undecided, ["undecided", "pending", "unresolved", "unconfirmed"]),
    ]

    private static let wordingWords = Set(questionWording.flatMap(\.1))

    static let decisionCues = questionWording.first { $0.0 == .decision }?.1 ?? []

    static let correctionMarkers: Set<String> = ["correction", "corrected", "corrects", "erratum"]

    static let correctionWords: Set<String> = [
        "corrected", "correction", "corrects", "revised", "revision", "replaced", "replaces",
        "superseded", "supersedes", "withdrawn", "withdrew", "retracted", "reverted", "instead",
        "rescheduled", "amended", "erratum",
    ]

    static let refusalWords: Set<String> = ["rejected", "declined", "vetoed", "refused"]

    static let decisionWords: Set<String> = [
        "decided", "decision", "agreed", "approved", "approval", "confirmed", "final",
        "finalized", "settled", "chose", "chosen", "accepted", "ratified",
    ]

    static let openWords: Set<String> = [
        "undecided", "unresolved", "pending", "tbd", "unconfirmed", "undetermined", "estimated",
        "estimate", "provisional", "provisionally",
    ]

    static let proposalWords: Set<String> = [
        "proposal", "propose", "proposed", "proposes", "suggest", "suggested", "suggestion",
        "draft", "maybe", "tentative", "idea", "pitch", "pitched", "considering", "recommend",
        "recommended", "recommends", "recommendation",
    ]

    static let holdingCues: Set<String> = [
        "not", "no", "never", "nothing", "none", "nobody", "neither", "nor", "without", "awaiting",
        "await", "awaits", "waiting", "pending", "until", "unless", "if", "once", "needs", "need",
        "requires", "require", "subject", "still", "yet", "tbd", "expected", "estimated",
        "provisional", "tentative", "tentatively", "may", "might", "could", "should", "would",
        "will",
    ]

    static let trailingCues: Set<String> = ["pending", "yet", "tbd", "awaited", "outstanding"]

    private static let shortenable: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "this", "that", "these", "those", "there",
        "who", "what", "when", "where", "which", "why", "how",
        "could", "would", "should", "might", "must", "may",
    ]

    private static let stopwords: Set<String> = [
        "a", "an", "the", "of", "to", "in", "on", "at", "for", "from", "by", "with", "about",
        "into", "onto", "over", "and", "or", "but", "if", "then", "than", "so", "that", "this",
        "these", "those", "it", "its", "i", "me", "my", "mine", "we", "us", "our", "ours", "you",
        "your", "he", "him", "she", "her", "they", "them", "their", "his", "there", "here",
        "what", "when", "where", "who", "whom", "whose", "which", "why", "how", "did", "do",
        "does", "done", "was", "were", "is", "are", "am", "be", "been", "being", "any", "some",
        "all", "can", "could", "would", "should", "will", "shall", "may", "might", "must", "have",
        "has", "had", "get", "got", "find", "tell", "give", "remember", "recall", "please",
        "exact", "exactly", "phrase", "evidence", "happened", "happen", "just", "still", "also",
        "really", "ever", "yet", "again", "go", "goes", "went", "gone", "anything", "something",
        "everything", "thing", "things", "much", "many", "very", "too", "as", "whether", "else",
        "ok", "okay", "know", "think", "thought", "wonder", "maybe", "prove", "use", "using",
        "s", "t", "re", "ve", "ll", "d",
    ]
}
