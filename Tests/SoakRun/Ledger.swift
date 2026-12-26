import Darwin
import Foundation

struct Entry {
    var kind: String
    var step: Int
    var at: Double
    var name: String
    var value = 0.0
}

final class Ledger: @unchecked Sendable {
    private let file: URL
    private let step: Int
    private let lock = NSLock()

    static func file(_ work: URL) -> URL { work.appendingPathComponent("list.txt") }

    init(_ work: URL) {
        file = Self.file(work)
        step = Int(ProcessInfo.processInfo.environment["SOAK_STEP"] ?? "") ?? 0
    }

    func note(_ kind: String, _ name: String, at date: Date = Date(), value: Double? = nil) {
        let data = Data("\(kind) \(step) \(date.timeIntervalSince1970) \(name)\(value.map { " \($0)" } ?? "")\n".utf8)
        lock.withLock {
            let handle = open(file.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            precondition(handle >= 0)
            precondition(data.withUnsafeBytes { Darwin.write(handle, $0.baseAddress, $0.count) } == data.count)
            close(handle)
        }
    }

    static func read(_ work: URL) throws -> [Entry] {
        try String(contentsOf: file(work), encoding: .utf8).split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 4, let step = Int(parts[1]), let at = Double(parts[2]) else { return nil }
            return Entry(kind: parts[0], step: step, at: at, name: parts[3], value: parts.count > 4 ? Double(parts[4]) ?? 0 : 0)
        }
        .sorted { $0.at < $1.at }
    }

    static func mark(_ date: Date) -> String {
        var left = UInt64(date.timeIntervalSince1970 * 10) % 2_985_984
        var letters = ""
        for _ in 0..<6 {
            letters.append(Character(UnicodeScalar(UInt8(98 + left % 12))))
            left /= 12
        }
        return "zq" + letters + "ax"
    }
}
