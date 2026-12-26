struct LabelCue: Equatable, Sendable {
    static let longestGap = 9

    let first: [UInt8]
    let second: [UInt8]

    init(_ first: String, _ second: String = "") {
        self.first = Array(first.utf8)
        self.second = Array(second.utf8)
    }

    static func mayAppear(_ cues: [LabelCue], in text: String) -> Bool {
        var text = text
        return text.withUTF8 { mayAppear(cues, in: $0) }
    }

    static func isPlain(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x00...0x7F, 0xA0...0xAC, 0xAE...0xDE, 0xE0...0xFF, 0x410...0x44F,
            0x2010...0x2027, 0x2030...0x205E, 0x20A0...0x20BF, 0x2190...0x23FF,
            0x2500...0x27BF, 0x3000...0x3029, 0x3041...0x3096, 0x30A0...0x30FF,
            0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xE000...0xF8FF, 0xFE0F, 0xFF01...0xFF1F,
            0xFFFC, 0xFFFD, 0x1F300...0x1FAFF:
            true
        default:
            false
        }
    }

    private static func mayAppear(
        _ cues: [LabelCue],
        in bytes: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        var followsWord = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte < 0x80 else {
                let (scalar, length) = decode(bytes, at: index)
                guard isPlain(scalar) else { return true }
                followsWord = false
                index += length
                continue
            }
            if !followsWord, cues.contains(where: { $0.starts(at: index, in: bytes) }) {
                return true
            }
            followsWord = isWordByte(byte)
            index += 1
        }
        return false
    }

    private func starts(at index: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard Self.matches(first, at: index, in: bytes) else { return false }
        guard !second.isEmpty else { return true }
        let end = index + first.count
        return (0...Self.longestGap).contains { Self.matches(second, at: end + $0, in: bytes) }
    }

    private static func matches(
        _ word: [UInt8],
        at index: Int,
        in bytes: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard index + word.count <= bytes.count else { return false }
        for offset in word.indices where bytes[index + offset] | 0x20 != word[offset] {
            return false
        }
        return true
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "a")...UInt8(ascii: "z"):
            true
        default:
            false
        }
    }

    private static func decode(
        _ bytes: UnsafeBufferPointer<UInt8>,
        at index: Int
    ) -> (scalar: UInt32, length: Int) {
        let lead = UInt32(bytes[index])
        let length = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2
        guard index + length <= bytes.count else { return (0xAD, length) }
        var scalar = lead & (0xFF >> UInt32(length + 1))
        for offset in 1..<length {
            scalar = scalar << 6 | UInt32(bytes[index + offset]) & 0x3F
        }
        return (scalar, length)
    }
}
