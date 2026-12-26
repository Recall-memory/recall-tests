import Foundation

package enum ExclusionEntry: Hashable, Sendable {
    case app(String)
    case site(String)

    package static func site(typed text: String) -> ExclusionEntry? {
        guard let host = host(in: text), host.contains(".") else { return nil }
        return .site(host)
    }

    private static func host(in text: String) -> String? {
        let host = ExclusionList.normalizedEntry(text)
        guard !host.isEmpty, host.utf8.count <= 253, URL(string: "https://\(host)/") != nil,
            host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                !label.isEmpty
                    && label.utf8.allSatisfy { byte in
                        byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
                            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    }
            })
        else { return nil }
        return host
    }

    package var isUnderstood: Bool {
        switch self {
        case .app(let id): id.contains(".") && !id.contains(where: \.isWhitespace)
        case .site(let entry): Self.host(in: entry) != nil
        }
    }

    package func matches(_ other: ExclusionEntry) -> Bool {
        switch (self, other) {
        case (.app(let one), .app(let two)): one.lowercased() == two.lowercased()
        case (.site(let one), .site(let two)):
            one == two
                || isUnderstood
                    && ExclusionList.normalizedEntry(one) == ExclusionList.normalizedEntry(two)
        default: false
        }
    }

    package func isCovered(by list: ExclusionList) -> Bool {
        switch self {
        case .app(let id): list.coversApp(bundleID: id)
        case .site(let entry):
            list.blockedHost(for: "https://\(ExclusionList.normalizedEntry(entry))/") != nil
        }
    }
}
