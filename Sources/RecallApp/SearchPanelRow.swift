import AppKit
import RecallKit
import RecallStorage
import SwiftUI

@MainActor
struct SearchPanelRow: View {
    let item: SearchItem
    let query: String
    let selected: Bool
    var marked = false
    var phrase = false
    var picture: NSImage?
    var tidied: String?
    var glass: GlassLook?
    @State private var hovered = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    private static let icons = NSCache<NSString, NSImage>()
    private var excerpt: String { tidied ?? Self.tidy(item) }

    static func tidy(_ item: SearchItem) -> String {
        guard case .screen(let moment) = item.source else { return item.snippet }
        return CapturedText.snippet(item.snippet, in: moment.text)
    }

    private var name: String {
        switch item.source {
        case .screen(let moment):
            moment.appName.isEmpty ? "Screen" : moment.appName
        case .audio(let record):
            record.speaker ?? (record.stream == .mic ? "Microphone" : "System audio")
        }
    }

    private var title: String {
        switch item.source {
        case .screen(let moment):
            var parts = [name]
            if !item.foundBy.isEmpty, let site = Self.site(moment.url), site != name {
                parts.append(site)
            }
            if !moment.windowTitle.isEmpty && !parts.contains(moment.windowTitle) {
                parts.append(moment.windowTitle)
            }
            return parts.joined(separator: "  ·  ")
        case .audio(let record):
            return record.speaker == nil
                ? name : "\(name)  ·  \(record.stream == .mic ? "Microphone" : "System audio")"
        }
    }

    private var heading: (title: String, context: String) {
        switch item.source {
        case .screen(let moment):
            var context: [String] = []
            if !item.foundBy.isEmpty, let site = Self.site(moment.url), site != name {
                context.append(site)
            }
            guard !moment.windowTitle.isEmpty, moment.windowTitle != name else {
                return (name, context.joined(separator: " · "))
            }
            return (moment.windowTitle, ([name] + context).joined(separator: " · "))
        case .audio(let record):
            return (
                name,
                record.speaker == nil
                    ? "" : record.stream == .mic ? "Microphone" : "System audio"
            )
        }
    }

    private var hint: String { reason == "Meaning" ? "Related" : "" }

    private static func site(_ address: String?) -> String? {
        guard let address, let parts = URLComponents(string: address),
            let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
            parts.user == nil, parts.password == nil,
            let host = parts.percentEncodedHost?.lowercased(), host.utf8.count <= 253,
            host.contains(".")
        else { return nil }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { return nil }
        }
        return host
    }

    private var reason: String {
        if item.foundBy.contains(.keyword) {
            if phrase { return "Phrase" }
            return item.foundBy.contains(.meaning) ? "Keywords + meaning" : "Keywords"
        }
        return item.foundBy.contains(.meaning) ? "Meaning" : ""
    }

    private var appIcon: NSImage? {
        guard case .screen(let moment) = item.source, !moment.bundleID.isEmpty else { return nil }
        let key = moment.bundleID as NSString
        if let image = Self.icons.object(forKey: key) { return image }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: moment.bundleID)
        else {
            return nil
        }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        Self.icons.countLimit = 128
        Self.icons.setObject(image, forKey: key)
        return image
    }

    private var time: String {
        let date = item.time
        let clock = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return clock }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, \(clock)" }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    var summary: String {
        let snippet =
            item.foundBy.isEmpty
            ? excerpt.replacingOccurrences(of: "**", with: "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            : String(highlighted.characters)
        let similar = item.similar > 0 ? "\(item.similar) similar moments" : ""
        return [title, similar, reason, time, String(snippet.prefix(160))].filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    var tip: String {
        "\(title)\n\(item.time.formatted(date: .complete, time: .standard))"
    }

    private var fill: Color {
        if let glass, selected || marked { return glass.selection(marked: marked) }
        if marked { return RecallPalette.selection.opacity(selected ? 0.36 : 0.27) }
        return selected
            ? RecallPalette.selection.opacity(0.16) : Color.primary.opacity(hovered ? 0.06 : 0)
    }

    var body: some View {
        HStack(spacing: PanelMetrics.gap) {
            preview.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PanelMetrics.tight) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    let heading = heading
                    Text(heading.title).lineLimit(1).truncationMode(.tail)
                        .font(.system(size: 13, weight: .semibold))
                    if !heading.context.isEmpty {
                        Text(heading.context).lineLimit(1).truncationMode(.tail)
                            .font(.system(size: 12)).foregroundStyle(.quiet)
                            .layoutPriority(-1)
                    }
                    if item.similar > 0 {
                        Text("+\(item.similar)").font(.caption.weight(.medium))
                            .foregroundStyle(.quiet)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.primary.opacity(glass == nil ? 0.08 : 0), in: Capsule())
                            .accessibilityLabel("\(item.similar) similar moments")
                    }
                    Spacer(minLength: 6)
                    if !hint.isEmpty {
                        Text(hint).font(.system(size: 12)).foregroundStyle(.quiet)
                            .fixedSize()
                        Text("·").foregroundStyle(.quiet)
                    }
                    Text(time).font(.system(size: 12).monospacedDigit()).foregroundStyle(.quiet)
                        .fixedSize().help(item.time.formatted(date: .complete, time: .standard))
                }
                Text(glass.marking(highlighted)).font(.system(size: 13)).lineLimit(1)
                    .foregroundStyle(.primary.opacity(0.86))
            }
            if differentiate && marked { Image(systemName: "checkmark.circle.fill") }
            if differentiate && selected { Image(systemName: "chevron.right") }
        }
        .padding(.horizontal, 10).frame(height: 66)
        .background(fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            if glass != nil, selected || marked {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        glass.accent.opacity(marked ? 1 : 0.75),
                        lineWidth: marked && selected ? 4 : marked ? 1.5 : 1
                    )
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .modifier(ThemeText(look: glass))
    }

    private var spoken: Bool {
        if case .audio = item.source { true } else { false }
    }

    private var preview: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return ZStack {
            shape.fill(
                spoken && glass == nil ? Color.indigo.opacity(0.13) : Color.primary.opacity(0.07)
            )
            if let picture {
                Image(nsImage: picture).resizable().scaledToFill()
            } else {
                icon(size: 26)
            }
        }
        .frame(width: SearchPictures.size.width, height: SearchPictures.size.height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
        .overlay(alignment: .bottomTrailing) {
            if picture != nil { badge.offset(x: 5, y: 4) }
        }
    }

    @ViewBuilder private var badge: some View {
        if spoken {
            Image(systemName: "waveform")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(.indigo, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else if let appIcon {
            Image(nsImage: appIcon).resizable().scaledToFit()
                .frame(width: 20, height: 20)
                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
        }
    }

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        if let appIcon {
            Image(nsImage: appIcon).resizable().scaledToFit().frame(width: size, height: size)
        } else {
            Image(systemName: spoken ? "waveform" : "macwindow")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(
                    glass.map { GlassLook.color($0.smallText) }
                        ?? (spoken ? Color.indigo : Color.secondary)
                )
        }
    }

    var highlighted: AttributedString {
        let raw = excerpt.isEmpty ? name : String(excerpt.prefix(400))
        let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard item.foundBy.contains(.keyword), !query.isEmpty else {
            return AttributedString(flat)
        }
        let terms = query.split { !$0.isLetter && !$0.isNumber }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if phrase {
            var result = AttributedString(flat)
            let words = flat.split { !$0.isLetter && !$0.isNumber }
            guard !terms.isEmpty, terms.count <= words.count else { return result }
            for index in 0...(words.count - terms.count) {
                let group = words[index..<(index + terms.count)]
                guard
                    group.elementsEqual(
                        terms,
                        by: {
                            $0.compare($1, options: options) == .orderedSame
                        }
                    ),
                    let first = group.first, let last = group.last,
                    !flat[first.startIndex..<last.endIndex].contains("…"),
                    let span = Range(first.startIndex..<last.endIndex, in: result)
                else { continue }
                result[span].font = .system(size: 13, weight: .semibold)
                result[span].backgroundColor = Color.yellow.opacity(0.32)
            }
            return result
        }
        let words = SearchQuery.tellingWords(query.split(whereSeparator: \.isWhitespace))
            .flatMap { word in word.split { !$0.isLetter && !$0.isNumber } }
        var result = AttributedString()
        let pieces = flat.components(separatedBy: "**")
        var closing = false
        for (index, text) in pieces.enumerated() {
            var piece = AttributedString(text)
            if index > 0, !closing, index + 1 < pieces.count,
                text.last?.isWhitespace == false,
                words.contains(where: {
                    text.range(of: $0, options: options.union(.anchored)) != nil
                })
            {
                piece.font = .system(size: 13, weight: .semibold)
                piece.backgroundColor = Color.yellow.opacity(0.32)
                closing = true
            } else {
                if index > 0 && !closing { result += AttributedString("**") }
                closing = false
            }
            result += piece
        }
        return result
    }
}
