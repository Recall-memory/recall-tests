import Foundation

enum ChangingTitle {
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty",
        "dev.warp.Warp-Stable", "co.zeit.hyper", "org.tabby", "com.raphaelamorim.rio",
    ]

    static func isTerminal(_ bundleID: String?) -> Bool {
        bundleID.map(terminals.contains) ?? false
    }

    static func onlySpinsOrCounts(
        _ title: String,
        since checked: String,
        inTerminal: Bool,
        privateWords: [String] = []
    ) -> Bool {
        if title == checked { return true }
        if isSame(title, checked, withoutSigns: false) { return true }
        return inTerminal && isSame(title, checked, withoutSigns: true)
            && !mayTurnPrivate(title, words: privateWords)
    }

    private static func isSame(_ title: String, _ checked: String, withoutSigns: Bool) -> Bool {
        let rest = steadyPart(title, withoutSigns: withoutSigns)
        return !rest.isEmpty && rest == steadyPart(checked, withoutSigns: withoutSigns)
    }

    private static func mayTurnPrivate(_ title: String, words: [String]) -> Bool {
        let rest = lettersAndCounts(title)
        return words.contains { word in
            let hidden = lettersAndCounts(word)
            return hidden.isEmpty || rest.localizedCaseInsensitiveContains(hidden)
        }
    }

    private static func lettersAndCounts(_ title: String) -> String {
        var part = String.UnicodeScalarView()
        for scalar in title.unicodeScalars
        where scalar != " " && !isSpinner(scalar) && !isSign(scalar) && !isDot(scalar) {
            guard isDigit(scalar) else {
                part.append(scalar)
                continue
            }
            if part.last != "0" { part.append("0") }
        }
        return String(part)
    }

    private static func steadyPart(_ title: String, withoutSigns: Bool) -> String {
        let scalars = Array(title.unicodeScalars)
        var part = String.UnicodeScalarView()
        var inNumber = false
        var afterSpace = true
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if isSpinner(scalar) || (withoutSigns && isLoneSign(at: index, in: scalars)) {
                index += 1
                continue
            }
            if withoutSigns, let end = endOfTrailingDots(from: index, in: scalars) {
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
        guard isSign(scalars[index]) || scalars[index] == "." else { return false }
        return (index == 0 || scalars[index - 1] == " ")
            && (index == scalars.count - 1 || scalars[index + 1] == " ")
    }

    private static func endOfTrailingDots(from index: Int, in scalars: [Unicode.Scalar]) -> Int? {
        guard isDot(scalars[index]), index > 0, scalars[index - 1].properties.isAlphabetic
        else { return nil }
        let end = scalars[index...].firstIndex { !isDot($0) } ?? scalars.count
        return end == scalars.count || scalars[end] == " " ? end : nil
    }

    private static func isSign(_ scalar: Unicode.Scalar) -> Bool {
        "|/-\\+!".unicodeScalars.contains(scalar)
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
