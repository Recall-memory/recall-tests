import Foundation

enum ServerJSON {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static var exactEncoder: JSONEncoder {
        let encoder = encoder
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(exactStamp(date))
        }
        return encoder
    }

    static func exactStamp(_ date: Date) -> String {
        VisualTool.stamp(VisualTool.lookupTime(for: date))
            .replacingOccurrences(of: ".000Z", with: "Z")
    }
}
