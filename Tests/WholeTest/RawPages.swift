import CommonCrypto
import Foundation

struct RawPages {
    private static let pageSize = 4096
    private static let reserve = 80
    private static let saltSize = 16

    let key: Data

    func counts(of needles: [String], in databaseURL: URL) throws -> [String: Int] {
        let journal = URL(fileURLWithPath: databaseURL.path + "-wal")
        let pages =
            Self.pages(in: try Data(contentsOf: databaseURL))
            + Self.frames(in: (try? Data(contentsOf: journal)) ?? Data())
        var counts = Dictionary(uniqueKeysWithValues: needles.map { ($0, 0) })
        for page in pages {
            let plain = try decrypt(page.data, number: page.number)
            for needle in needles where plain.range(of: Data(needle.utf8)) != nil {
                counts[needle, default: 0] += 1
            }
        }
        return counts
    }

    static func pages(in file: Data) -> [(number: Int, data: Data)] {
        (0..<(file.count / pageSize)).map { index in
            let start = index * pageSize
            return (index + 1, file.subdata(in: start..<(start + pageSize)))
        }
    }

    static func frames(in journal: Data) -> [(number: Int, data: Data)] {
        let size = 24 + pageSize
        return stride(from: 32, through: journal.count - size, by: size).map { start in
            let number = journal.subdata(in: start..<(start + 4)).reduce(0) { $0 << 8 | Int($1) }
            return (number, journal.subdata(in: (start + 24)..<(start + size)))
        }
    }

    func decrypt(_ page: Data, number: Int) throws -> Data {
        let end = Self.pageSize - Self.reserve
        let encrypted = page.subdata(in: (number == 1 ? Self.saltSize : 0)..<end)
        let start = page.subdata(in: end..<(end + kCCBlockSizeAES128))
        var plain = Data(count: encrypted.count)
        let capacity = plain.count
        var moved = 0
        let status = plain.withUnsafeMutableBytes { output in
            encrypted.withUnsafeBytes { input in
                key.withUnsafeBytes { key in
                    start.withUnsafeBytes { start in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            key.baseAddress,
                            key.count,
                            start.baseAddress,
                            input.baseAddress,
                            input.count,
                            output.baseAddress,
                            capacity,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw CocoaError(.fileReadCorruptFile) }
        return plain
    }
}
