import Foundation

enum ChangingTitle {
    static func onlySpinsOrCounts(_ title: String, since checked: String) -> Bool {
        if title == checked { return true }
        let rest = steadyPart(title)
        return !rest.isEmpty && rest == steadyPart(checked)
    }

    static func steadyPart(_ title: String) -> String {
        let scalars = Array(title.unicodeScalars)
        var part = String.UnicodeScalarView()
        var inNumber = false
        var afterSpace = true
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if isSpinner(scalar) || isLoneSign(at: index, in: scalars) {
                index += 1
                continue
            }
            if let end = endOfTrailingDots(from: index, in: scalars) {
                index = end
                continue
            }
            index += 1
            if isDigit(scalar) {
                if !inNumber { part.append("0") }
                inNumber = true
                afterSpace = false
                continue
            }
            inNumber = false
            guard scalar == " " else {
                part.append(scalar)
                afterSpace = false
                continue
            }
            if !afterSpace { part.append(scalar) }
            afterSpace = true
        }
        if part.last == " " { part.removeLast() }
        return String(part)
    }

    private static func isLoneSign(at index: Int, in scalars: [Unicode.Scalar]) -> Bool {
        guard "|/-\\+".unicodeScalars.contains(scalars[index]) else { return false }
        return (index == 0 || scalars[index - 1] == " ")
            && (index == scalars.count - 1 || scalars[index + 1] == " ")
    }

    private static func endOfTrailingDots(from index: Int, in scalars: [Unicode.Scalar]) -> Int? {
        guard isDot(scalars[index]), index > 0, scalars[index - 1].properties.isAlphabetic
        else { return nil }
        let end = scalars[index...].firstIndex { !isDot($0) } ?? scalars.count
        return end == scalars.count || scalars[end] == " " ? end : nil
    }

    private static func isDot(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "." || scalar == "\u{2026}"
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    private static func isSpinner(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2800...0x28FF, 0x25D0...0x25D7, 0x25DC...0x25E1, 0x25F4...0x25F7, 0x2720...0x274B,
            0x00B7, 0x25CB, 0x25CF:
            true
        default: false
        }
    }
}
