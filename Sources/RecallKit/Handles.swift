import Foundation
import RecallCore

public struct Handle: Equatable, Sendable {
    public let name: String
    public let lastSeen: Date
}

public enum Handles {
    public static let limit = 3

    public static func find(in moments: [Moment], limit: Int = limit) -> [Handle] {
        var lastSeen: [String: Date] = [:]
        for moment in moments {
            guard let url = moment.url, let name = name(of: url) else { continue }
            let seen = max(moment.updatedAt ?? moment.timestamp, moment.timestamp)
            lastSeen[name] = max(lastSeen[name] ?? .distantPast, seen)
        }
        let newest = lastSeen.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
        }
        return newest.prefix(max(0, limit)).map { Handle(name: $0.key, lastSeen: $0.value) }
    }

    public static func name(of url: String) -> String? {
        guard let components = URLComponents(string: url),
            let host = components.host?.lowercased()
        else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        if ["github.com", "www.github.com"].contains(host), parts.count >= 4,
            Int(parts[3]) != nil
        {
            let kind = ["pull": "PR", "issues": "issue"][parts[2]]
            let repo = "\(parts[0])/\(parts[1])".lowercased()
            return kind.map { "\($0) \(repo)#\(parts[3])" }
        }
        guard host.hasSuffix(".atlassian.net") || host == "linear.app" else { return nil }
        let marker = host == "linear.app" ? "issue" : "browse"
        let ticket = zip(parts, parts.dropFirst()).first { before, part in
            before == marker && isTicketKey(part)
        }
        return ticket?.1
    }

    static func isTicketKey(_ part: String) -> Bool {
        let pieces = part.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 2, let key = pieces.first, let number = pieces.last else {
            return false
        }
        return (2...10).contains(key.count) && key.first?.isUppercase == true
            && key.allSatisfy { ($0.isUppercase || $0.isNumber) && $0.isASCII }
            && (1...6).contains(number.count) && number.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
