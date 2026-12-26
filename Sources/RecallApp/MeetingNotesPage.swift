import AppKit
import SwiftUI

private struct Jump: Equatable {
    enum Place: Hashable {
        case top, row(UUID), transcript, line(Int)
    }

    let id = UUID()
    let place: Place
}

struct MeetingNotesPage: View {
    @ObservedObject var model: MeetingNotesModel
    @FocusState private var focus: UUID?
    @State private var showsTranscript = false
    @State private var hovered: MeetingNotesSection?
    @State private var hoveredRow: UUID?
    @State private var linked: Int?
    @State private var origin: UUID?
    @State private var jump: Jump?
    @State private var asksCalendar = false

    var body: some View {
        VStack(spacing: 0) {
            page
            Divider()
            footer
        }
        .background(Color(nsColor: .textBackgroundColor))
        .toolbar { tools }
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Fill From Calendar…") {
                    asksCalendar = true
                    jump = Jump(place: .top)
                }
                .disabled(model.matching)
                Button("Refresh Transcript") { model.refresh() }
                    .disabled(model.loading)
                Divider()
                Button("Copy Meeting Context") { model.copy(notes: false) }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            Button("Copy Notes") { model.copy(notes: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(model.loading)
        }
    }

    private var page: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heading.id(Jump.Place.top)
                    if !model.draft.warning.isEmpty {
                        Text(
                            "Recall picked these lines from the call. Check them before you share. Works best in English."
                        )
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                    }
                    if !model.microphoneOnly { quiet(model.source).padding(.top, 4) }
                    ForEach(MeetingNotesSection.allCases) { section in
                        if section != .quotes || !items(section).isEmpty { list(section) }
                    }
                    title("Notes").padding(.top, 28)
                    writing.padding(.top, 8)
                    fold
                }
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 28)
                .frame(maxWidth: 664, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: jump) { _, jump in
                guard let place = jump?.place else { return }
                Task {
                    withAnimation {
                        reader.scrollTo(
                            place,
                            anchor: place == .transcript || place == .top ? .top : .center
                        )
                    }
                }
            }
            .onChange(of: focus) { _, row in
                guard let row else { return }
                Task { reader.scrollTo(Jump.Place.row(row)) }
            }
            .onChange(of: model.loading) { linked = nil }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField(
                "Meeting title",
                text: $model.draft.title,
                prompt: Text("Add a title"),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.largeTitle.bold())
            .accessibilityLabel("Meeting title")
            Text("\(model.appName)  ·  \(model.range.shown())")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                TextField(
                    "Names or tags",
                    text: $model.draft.participants,
                    prompt: Text("Add names or tags"),
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .accessibilityLabel("Names or tags")
                if !model.draft.participants.isEmpty, !model.draft.usedInvite {
                    Text("Not confirmed as present").font(.callout).foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            if model.draft.usedInvite {
                quiet(
                    "Includes unverified Calendar suggestions. Check them before copying. Invitees may not have attended or spoken."
                )
            }
            if asksCalendar { calendar }
            if !model.notices.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.notices, id: \.self) { notice in
                        Label {
                            Text(notice).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        .font(.callout)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Warning: \(notice)")
                        .accessibilityAddTraits(.isStaticText)
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private var calendar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            quiet(
                "Recall looks for a matching event and fills empty fields. macOS may ask for full Calendar access. Invitees are not confirmed attendees or speakers."
            )
            Button("Cancel") { asksCalendar = false }
            Button("Continue") {
                asksCalendar = false
                model.useSuggestions()
            }
        }
        .controlSize(.small)
    }

    private func items(_ section: MeetingNotesSection) -> [MeetingNotesItem] {
        model.draft.sections[section] ?? []
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func list(_ section: MeetingNotesSection) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                title(section.rawValue)
                Button {
                    focus = model.add(to: section)
                } label: {
                    Image(systemName: "plus").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .opacity(hovered == section ? 1 : 0.02)
                .accessibilityLabel("Add to \(section.rawValue)")
                Spacer(minLength: 0)
            }
            .padding(.bottom, 2)
            ForEach(items(section)) { row($0, in: section) }
            if items(section).isEmpty {
                Button("Add a line") { focus = model.add(to: section) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 3)
            }
        }
        .padding(.top, 28)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = section } else if hovered == section { hovered = nil }
        }
    }

    private func row(_ item: MeetingNotesItem, in section: MeetingNotesSection) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if section == .todos {
                Toggle(
                    item.isBlank ? section.line : item.text,
                    isOn: Binding(
                        get: { item.done },
                        set: { _ in model.toggle(item.id, in: section) }
                    )
                )
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 17)
            } else {
                Text("•").frame(width: 17).accessibilityHidden(true)
            }
            TextField(
                section.rawValue,
                text: Binding(
                    get: { items(section).first { $0.id == item.id }?.text ?? "" },
                    set: { model.set($0, for: item.id, in: section) }
                ),
                prompt: Text("Type here"),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .labelsHidden()
            .accessibilityLabel(section.line)
            .strikethrough(item.done)
            .foregroundStyle(item.done ? .secondary : .primary)
            .focused($focus, equals: item.id)
            .onSubmit { focus = model.add(to: section, after: item.id) }
            .onKeyPress(keys: [.delete, "\u{7F}"]) { _ in
                let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                guard item.isBlank, editor?.hasMarkedText() != true else { return .ignored }
                focus = model.removeBlank(item.id, in: section)
                return .handled
            }
            if let source = item.source { place(source, from: item.id) }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            .quaternary.opacity(focus == item.id ? 0.5 : hoveredRow == item.id ? 0.3 : 0),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .padding(.horizontal, -8)
        .onHover { inside in
            if inside { hoveredRow = item.id } else if hoveredRow == item.id { hoveredRow = nil }
        }
        .id(Jump.Place.row(item.id))
    }

    private func place(_ source: MeetingNotesItem.Source, from row: UUID) -> some View {
        Button {
            showsTranscript = true
            origin = row
            linked =
                model.lines.first { line in
                    source.recordID.map { $0 == line.recordID }
                        ?? (line.time == source.time && line.stream == source.stream)
                }?.id
            jump = Jump(place: linked.map { .line($0) } ?? .transcript)
        } label: {
            Text(MeetingNotesRange.clock(source.time, seconds: false))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .underline(hoveredRow == row)
        }
        .buttonStyle(.plain)
        .help("Show in transcript · \(source.stream)")
        .accessibilityLabel(
            "Show in transcript, \(MeetingNotesRange.clock(source.time, seconds: false)), \(source.stream)"
        )
    }

    private var writing: some View {
        ZStack(alignment: .topLeading) {
            if model.draft.notes.isEmpty {
                Text("Type anything…").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            MeetingNotesText(text: model.draft.notes) { model.editNotes($0) }
        }
    }

    private var fold: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Button {
                showsTranscript.toggle()
                linked = nil
                origin = nil
                if showsTranscript { jump = Jump(place: .transcript) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showsTranscript ? 90 : 0))
                    Text("Transcript").font(.headline)
                    Text(count).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsTranscript ? "Expanded" : "Collapsed")
            .id(Jump.Place.transcript)
            caption
            if showsTranscript {
                MeetingTranscript(lines: model.lines, linked: linked) {
                    guard let origin else { return }
                    linked = nil
                    jump = Jump(place: .row(origin))
                }
                .equatable()
            }
        }
        .padding(.top, 28)
    }

    private var count: String {
        model.loading
            ? "Loading…" : model.lines.count == 1 ? "1 line" : "\(model.lines.count) lines"
    }

    @ViewBuilder private var caption: some View {
        if model.concern == nil { quiet(model.status) }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !model.feedback.isEmpty { Text(model.feedback).font(.callout) }
            Text(
                "\(Text("Not saved.").fontWeight(.semibold).foregroundStyle(.primary)) Copy your notes to keep them. Recall asks before you close or quit with edits. Changing which apps are hidden or deleting recent history discards them."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension MeetingNotesLine {
    fileprivate var place: Jump.Place { .line(id) }
}

private struct MeetingTranscript: View, Equatable {
    let lines: [MeetingNotesLine]
    let linked: Int?
    let back: () -> Void

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.linked == other.linked && one.lines == other.lines
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(lines, id: \.place) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(MeetingNotesRange.clock(line.time))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .textSelection(.enabled)
                        .frame(width: 82, alignment: .leading)
                    Image(systemName: line.stream == "Microphone" ? "mic" : "speaker.wave.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .help(line.stream)
                        .accessibilityLabel(line.stream)
                    Text(line.quote).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if linked == line.id {
                        Button("Back to Note", action: back).buttonStyle(.link)
                    }
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 8)
                .background(
                    linked == line.id ? Color.accentColor.opacity(0.14) : .clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .padding(.horizontal, -8)
            }
        }
    }
}

private struct MeetingNotesText: NSViewRepresentable {
    let text: String
    let changed: @MainActor (String) -> Void

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var changed: @MainActor (String) -> Void

        init(_ changed: @escaping @MainActor (String) -> Void) { self.changed = changed }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            changed(view.string)
            Task { [weak view] in
                guard let view else { return }
                view.window?.layoutIfNeeded()
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(changed) }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        view.isRichText = false
        view.isVerticallyResizable = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .labelColor
        view.defaultParagraphStyle = style
        view.typingAttributes[.paragraphStyle] = style
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        view.setAccessibilityLabel("Notes")
        view.string = text
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.changed = changed
        if view.string != text, !view.hasMarkedText() { view.string = text }
    }

    static func dismantleNSView(_ view: NSTextView, coordinator: Coordinator) {
        view.delegate = nil
        view.undoManager?.removeAllActions()
        view.string = ""
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize?
    {
        guard let width = proposal.width, width.isFinite, width > 0,
            let container = nsView.textContainer, let layout = nsView.layoutManager
        else { return nil }
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: max(44, ceil(layout.usedRect(for: container).height)))
    }
}
