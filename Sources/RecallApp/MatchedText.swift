import SwiftUI

struct MatchedText: View, Equatable {
    static let mark = "recall.search.match"

    let text: String
    let matches: SearchMatches
    let current: Int?
    var layout: CapturedText?

    private nonisolated var pieces: [CapturedText.Piece] {
        layout?.pieces
            ?? [CapturedText.Piece(style: .body, source: text.startIndex..<text.endIndex)]
    }

    private var target: String.Index? {
        guard let current, matches.stops.indices.contains(current) else { return nil }
        return matches.stops[current].lowerBound
    }

    var body: some View {
        styled(marked())
            .textSelection(.enabled)
            .background(alignment: .topLeading) {
                if let target {
                    styled(marked(through: target))
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .accessibilityHidden(true)
                        .overlay(alignment: .bottom) {
                            Color.clear.frame(height: 1).id(Self.mark)
                        }
                }
            }
    }

    private func styled(_ text: AttributedString) -> some View {
        ThemedText(text: text)
            .lineSpacing(4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    nonisolated func marked(through target: String.Index? = nil) -> AttributedString {
        var result = AttributedString()
        for piece in pieces {
            guard let source = piece.source else {
                result += Self.run(piece.literal, piece.style)
                continue
            }
            var start = source.lowerBound
            for word in words(in: source) {
                let word = word.clamped(to: source)
                result += Self.run(text[start..<word.lowerBound], piece.style)
                var found = Self.run(text[word], piece.style)
                found.font = Self.font(piece.style).weight(.semibold)
                found.foregroundColor = .primary
                found.backgroundColor = Color.yellow.opacity(0.32)
                result += found
                start = word.upperBound
                if let target, word.contains(target) { return result }
            }
            result += Self.run(text[start..<source.upperBound], piece.style)
        }
        return result
    }

    private nonisolated func words(in source: Range<String.Index>) -> ArraySlice<
        Range<String.Index>
    > {
        var low = 0
        var high = matches.words.count
        while low < high {
            let middle = (low + high) / 2
            if matches.words[middle].upperBound <= source.lowerBound {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return matches.words[low...].prefix { $0.lowerBound < source.upperBound }
    }

    private nonisolated static func run(_ text: some StringProtocol, _ style: CapturedText.Style)
        -> AttributedString
    {
        var run = AttributedString(String(text))
        run.font = font(style)
        switch style {
        case .label, .caption: run.foregroundColor = .primary.opacity(0.68)
        case .heading, .body, .gap: break
        }
        if style == .heading { run.accessibilityHeadingLevel = .h3 }
        if style == .caption { run.accessibilityHeadingLevel = .h2 }
        return run
    }

    private nonisolated static func font(_ style: CapturedText.Style) -> Font {
        switch style {
        case .body: .body
        case .heading: .body.weight(.semibold)
        case .label: .callout
        case .caption: .subheadline.weight(.semibold)
        case .gap: .system(size: 7)
        }
    }
}
