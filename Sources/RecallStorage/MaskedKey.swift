import Foundation

struct MaskedKey: Sendable {
    private let mask: Data
    private let masked: Data

    init(_ key: Data) {
        var random = SystemRandomNumberGenerator()
        let mask = Data(key.map { _ in UInt8.random(in: .min ... .max, using: &random) })
        self.mask = mask
        masked = Self.combine(key, mask)
    }

    var plain: Data { Self.combine(masked, mask) }

    private static func combine(_ one: Data, _ other: Data) -> Data {
        Data(zip(one, other).map { $0 ^ $1 })
    }
}
