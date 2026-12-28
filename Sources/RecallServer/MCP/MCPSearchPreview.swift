import Foundation

enum MCPSearchPreview {
    static let budget = 480
    static let hint = "Preview. Set limit=20 for full results."

    static func encode(_ masked: JSONValue) throws -> Data {
        let encoder = ServerJSON.encoder
        let full = try encoder.encode(masked)
        guard full.count > budget, var reply = masked.objectValue,
            case .array(let hits) = reply["results"]
        else { return full }

        var note = hint
        if let warning = reply["note"]?.stringValue {
            let short = try encoder.encode(warning).count <= 120
            let omitted = "Search warning omitted."
            let missing = ServiceSearch.missingWordNote
            let long = warning.hasPrefix(missing) ? missing + " " + omitted : omitted
            note = (short ? warning : long) + " " + hint
        }
        reply["note"] = .string(note)
        reply["results"] = .array([])
        let available = budget - (try encoder.encode(reply).count)
        var remaining = available
        var kept: [JSONValue] = []
        for hit in hits {
            let size = try encoder.encode(hit).count + (kept.isEmpty ? 0 : 1)
            guard size <= remaining else { break }
            kept.append(hit)
            remaining -= size
        }
        if kept.isEmpty, let first = hits.first {
            kept = [try excerpt(first, bytes: available)]
        }
        reply["results"] = .array(kept)
        return try encoder.encode(reply)
    }

    static func webSearches(_ masked: JSONValue) throws -> Data {
        let encoder = ServerJSON.encoder
        let full = try encoder.encode(masked)
        let limit = 4_000
        guard full.count > limit, var reply = masked.objectValue,
            case .array(let searches) = reply["searches"]
        else { return full }

        reply["note"] = .string(hint)
        reply["searches"] = .array([])
        var remaining = limit - (try encoder.encode(reply).count)
        var kept: [JSONValue] = []
        for (index, search) in searches.enumerated() {
            guard var fields = search.objectValue, let query = fields["query"]?.stringValue else {
                throw APIError.badRequest(hint)
            }
            if index > 0 { remaining -= 1 }
            fields["query"] = .string("")
            let overhead = try encoder.encode(fields).count
            let share = remaining / (searches.count - index)
            let space = (share >= overhead + 3 ? share : remaining) - overhead
            guard space >= 3 else { break }
            let shown =
                try encoder.encode(query).count - 2 <= space ? query : prefix(query, bytes: space)
            fields["query"] = .string(shown)
            remaining -= try encoder.encode(fields).count
            kept.append(.object(fields))
        }
        guard !kept.isEmpty else { throw APIError.badRequest(hint) }
        reply["searches"] = .array(kept)
        return try encoder.encode(reply)
    }

    private static func excerpt(_ hit: JSONValue, bytes: Int) throws -> JSONValue {
        guard var fields = hit.objectValue, let snippet = fields["snippet"]?.stringValue else {
            throw APIError.badRequest(hint)
        }
        let encoder = ServerJSON.encoder
        fields["snippet"] = .string("")
        let size = try encoder.encode(snippet).count - 2
        let minimum = min(96, size)
        for key in ["url", "windowTitle", "speaker", "app"] {
            if try encoder.encode(fields).count + minimum <= bytes { break }
            fields[key] = nil
        }
        let space = bytes - (try encoder.encode(fields).count)
        guard space >= min(size, 3) else { throw APIError.badRequest(hint) }
        if size <= space {
            fields["snippet"] = .string(snippet)
        } else {
            fields["snippet"] = .string(try prefix(snippet, bytes: space))
        }
        return .object(fields)
    }

    private static func prefix(_ text: String, bytes: Int) throws -> String {
        let encoder = ServerJSON.encoder
        var low = 0
        var high = text.prefix(bytes).count
        while low < high {
            let middle = (low + high + 1) / 2
            let candidate = String(text.prefix(middle)) + "…"
            if try encoder.encode(candidate).count - 2 <= bytes {
                low = middle
            } else {
                high = middle - 1
            }
        }
        var part = text.prefix(low)
        if let start = part.lastIndex(of: "["), text[start...].hasPrefix("[REDACTED:"),
            !part[start...].contains("]")
        {
            part = part[..<start]
        }
        return String(part) + "…"
    }
}
