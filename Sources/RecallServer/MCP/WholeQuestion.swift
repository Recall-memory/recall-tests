import Foundation

enum WholeQuestion {
    private static let asking: Set<String> = [
        "what", "when", "where", "who", "whom", "whose", "which", "why", "how",
    ]
    private static let verbs: Set<String> = [
        "did", "do", "does", "is", "are", "am", "was", "were", "has", "have", "had", "can",
        "could", "should", "would", "will",
    ]
    private static let afterAsking = verbs.union([
        "didn", "don", "doesn", "isn", "aren", "wasn", "weren", "hasn", "haven", "hadn", "couldn",
        "shouldn", "wouldn",
    ])
    private static let people: Set<String> = ["i", "you", "we", "they", "anyone", "anybody"]
    private static let subjects = people.union([
        "he", "she", "it", "this", "that", "these", "those", "there", "the", "a", "an", "my",
        "our", "your", "any",
    ])
    private static let looking: Set<String> = [
        "find", "tell", "show", "remember", "look", "search",
    ]

    static func isAsked(_ text: String) -> Bool {
        let words = AskQuestion.fold(text)
        guard words.count > 2 else { return false }
        if isRequest(words) {
            let wanted = words.dropFirst(2).first { $0 != "please" }
            return wanted.map(looking.contains) == true && words.contains(where: asking.contains)
        }
        let end = text.last { !$0.isWhitespace && !"\"'”’)".contains($0) }
        if end == "?" || end == "？" {
            return verbs.contains(words[0]) || words.contains(where: asking.contains)
        }
        return startsLikeOne(words)
    }

    private static func isRequest(_ words: [String]) -> Bool {
        ["can", "could", "would", "will"].contains(words[0]) && ["you", "we"].contains(words[1])
    }

    private static func startsLikeOne(_ words: [String]) -> Bool {
        let next = words[1]
        if next == "s" && asking.contains(words[0]) {
            return ["the", "my", "our"].contains(words[2])
        }
        switch words[0] {
        case "which", "whose":
            return words[1..<min(5, words.count)].contains(where: afterAsking.contains)
        case "how" where ["many", "much", "often", "long"].contains(next):
            return words[2..<min(5, words.count)].contains(where: afterAsking.contains)
        case "what" where words.count > 3 && !afterAsking.contains(next):
            return verbs.contains(words[2]) && subjects.contains(words[3])
        case "did", "does":
            return next != "not"
        case "do", "have", "had":
            return people.contains(next)
        default:
            return asking.contains(words[0])
                ? afterAsking.contains(next)
                : verbs.contains(words[0]) && subjects.contains(next)
        }
    }
}
