import RecallTestSupport
import Testing

@testable import RecallServer

private let visiblePieces = [
    "a", "Z", " ", "é", "e\u{301}", "🎉", "👩‍👩‍👧‍👦", "❤\u{FE0F}", "日本", "{\"q\":", "\n", "\r", "\t",
    "\u{2028}", "\u{2029}",
]

private let hiddenRanges: [ClosedRange<UInt32>] = [
    0x80...0x9F, 0xE0000...0xE007F, 0xE0100...0xE01EF, 0x2060...0x2064, 0x00AD...0x00AD,
    0x034F...0x034F, 0x180E...0x180E, 0x200B...0x200B, 0x3164...0x3164, 0xFEFF...0xFEFF,
    0x061C...0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069,
]

private func pick<T>(_ items: [T], _ rng: inout SeededGenerator) -> T {
    items[Int.random(in: 0..<items.count, using: &rng)]
}

private func text(
    _ rng: inout SeededGenerator,
    upTo count: Int
) -> (input: String, visible: String) {
    var input = String.UnicodeScalarView()
    var visible = String.UnicodeScalarView()
    for _ in 0..<Int.random(in: 0...count, using: &rng) {
        if Bool.random(using: &rng) {
            let piece = pick(visiblePieces, &rng).unicodeScalars
            input += piece
            visible += piece
        } else if let hidden = Unicode.Scalar(
            UInt32.random(in: pick(hiddenRanges, &rng), using: &rng)
        ) {
            input.append(hidden)
        }
    }
    return (String(input), String(visible))
}

@Test(arguments: 1...200) func mcpVisibleDropsOnlyHiddenScalars(seed: UInt64) {
    var rng = SeededGenerator(seed: seed &* 0x9E37_79B9_7F4A_7C15)
    let (input, visible) = text(&rng, upTo: 30)
    let shown = MCPTools.visible(input)
    #expect(
        Array(shown.unicodeScalars) == Array(visible.unicodeScalars),
        "\(input.debugDescription)"
    )
    #expect(
        Array(MCPTools.visible(shown).unicodeScalars) == Array(shown.unicodeScalars),
        "\(input.debugDescription)"
    )
}

@Test(arguments: 1...200) func recapLineIsShortAndFlat(seed: UInt64) {
    var rng = SeededGenerator(seed: seed &* 0x9E37_79B9_7F4A_7C15)
    let input = text(&rng, upTo: 120).input
    let line = DayRecap.oneLine(input)
    #expect(line.unicodeScalars.count <= DayRecap.titleLimit, "\(input.debugDescription)")
    #expect(
        !line.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.isBidiControl
                || $0 == "\u{2028}" || $0 == "\u{2029}"
        },
        "\(input.debugDescription)"
    )
}
