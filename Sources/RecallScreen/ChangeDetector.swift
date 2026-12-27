import CryptoKit
import Foundation

public struct ChangeDetector: Sendable {
    public private(set) var lastFingerprint: String?

    public init(lastFingerprint: String? = nil) {
        self.lastFingerprint = lastFingerprint
    }

    public func hasChanged(_ snapshot: ScreenSnapshot) -> Bool {
        Self.fingerprint(of: snapshot) != lastFingerprint
    }

    public mutating func markSaved(_ snapshot: ScreenSnapshot) {
        lastFingerprint = Self.fingerprint(of: snapshot)
    }

    public static func fingerprint(of snapshot: ScreenSnapshot) -> String {
        let parts = [
            snapshot.bundleID,
            snapshot.windowTitle,
            snapshot.url ?? "",
            normalize(snapshot.text),
        ]
        let joined = parts.joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    package static func isIdentical(_ one: ScreenSnapshot, _ other: ScreenSnapshot) -> Bool {
        sameBytes(one.bundleID, other.bundleID) && sameBytes(one.windowTitle, other.windowTitle)
            && sameBytes(one.url ?? "", other.url ?? "") && sameBytes(one.text, other.text)
    }

    private static func sameBytes(_ one: String, _ other: String) -> Bool {
        var one = one
        var other = other
        return one.withUTF8 { left in
            other.withUTF8 { right in
                left.count == right.count
                    && (left.isEmpty
                        || memcmp(left.baseAddress, right.baseAddress, left.count) == 0)
            }
        }
    }

    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
