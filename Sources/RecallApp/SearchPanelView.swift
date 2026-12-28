import AppKit
import RecallKit
import RecallStorage
import SwiftUI

@MainActor
struct SearchPanelView: View {
    @ObservedObject var model: SearchPanelModel
    @ObservedObject var marks: SearchSelectionModel
    let canAccess: @MainActor (CaptureContext) -> Bool
    let dismiss: () -> Void
    var openSettings: () -> Void = {}
    var openMenu: () -> Void = {}
    var actions = SearchSelectionActions()
    var replay: () -> Void = {}
    @ObservedObject var keepOpen = KeepOpen()
    var toggleKeepOpen: (() -> Void)?
    var moved: () -> Void = {}

    @FocusState private var focused: Bool
    @State private var slow = false

    var body: some View {
        ZStack {
            if model.searchStarted {
                search
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .opacity(model.settings == nil ? 1 : 0)
                    .disabled(model.settings != nil)
                    .allowsHitTesting(model.settings == nil)
                    .accessibilityHidden(model.settings != nil)
            }
            if let settings = model.settings {
                ViewerSettings(model: settings, back: model.returnToSearch)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { handle }
        .environment(\.panelMoved, moved)
        .modifier(ThemedPanel())
    }

    private var search: some View {
        let context = model.search?.context
        let session = context == nil ? nil : model.timeline
        let covered = model.listCovered
        return ZStack {
            VStack(spacing: 0) {
                header.modifier(ThemeWords())
                if model.filtered { activeFilters.modifier(ThemeWords()) }
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                footer.modifier(ThemeWords())
            }
            .task(id: model.focus) {
                await Task.yield()
                if !Task.isCancelled, !model.listCovered { focused = true }
            }
            .onChange(of: covered) { _, hidden in
                if hidden {
                    focused = false
                    marks.cancelPointer(restoring: false)
                }
            }
            .opacity(covered ? 0 : 1)
            .disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            if session == nil, let item = model.detail, let context {
                MomentDetail(
                    item: item,
                    context: context,
                    request: model.opened ?? model.completed,
                    canAccess: { model.detail == item && canAccess(context) },
                    onBack: model.back,
                    onTimeline: { model.openTimeline() },
                    onCopy: { model.copyText() },
                    copied: model.copied,
                    onStep: model.step,
                    canStep: model.canStep,
                    offloaded: model.search?.offloaded,
                    audio: { model.audioCapture },
                    onPlayer: { model.detailPlayer = $0 }
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("recall.search.detail")
            }
            if let session, let context {
                MomentTimeline(
                    items: session.items,
                    context: context,
                    canAccess: model.gate(session) { canAccess(context) },
                    onBack: {
                        guard model.visibleTimeline === session else { return }
                        model.closeTimeline()
                        if !model.listCovered { focused = true }
                    },
                    offloaded: model.search?.offloaded,
                    player: session.player
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("recall.search.timeline")
            }
        }
        .task(
            id: model.search == nil
                ? nil : SearchTurn(request: model.request, attempt: model.attempt)
        ) {
            if let search = model.search { await model.refresh(model.request, using: search) }
        }
        .task(id: model.latestWatch) {
            guard model.latestWatch != nil, let search = model.search else { return }
            await model.watchLatest(using: search) { canAccess(search.context) }
        }
        .task(id: model.search != nil && !model.listCovered) {
            guard !model.listCovered, let search = model.search else { return }
            await model.watchRows(using: search) { canAccess(search.context) }
        }
        .task(id: model.newWordsWatch) {
            guard model.newWordsWatch != nil, let search = model.search else { return }
            await model.watchNewWords(using: search) { canAccess(search.context) }
        }
        .task(id: model.pageDemand) {
            guard model.pageDemand != nil, let search = model.search else { return }
            await model.loadMore(using: search) { canAccess(search.context) }
        }
        .task(id: model.latestDemand) {
            guard model.latestDemand != nil, let search = model.search else { return }
            await model.showLatest(using: search) { canAccess(search.context) }
        }
        .task(id: model.search != nil && model.completed != nil) {
            guard model.completed != nil else { return }
            if let options = try? await model.search?.filters(), !Task.isCancelled {
                model.apps = options.apps
                model.speakers = options.speakers
            }
        }
    }

    private var hint: String { "Search what you saw or heard" }

    private var header: some View {
        HStack(spacing: PanelMetrics.gap) {
            ZStack {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(ThemeInk(role: focused ? .accent : .secondary))
                    .opacity(slow ? 0 : 1)
                    .accessibilityHidden(true)
                if slow {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching history")
                }
            }
            .frame(width: PanelMetrics.control, height: PanelMetrics.control)
            .allowsHitTesting(false)
            .task(id: model.showsProgress) {
                guard model.showsProgress, model.search != nil else {
                    slow = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { slow = true }
            }
            ThemeField(title: hint, text: $model.request.query, isFocused: focused)
                .font(.system(size: 23))
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityLabel("Search Recall")
                .accessibilityHint(model.request.query.isEmpty ? hint : "")
                .accessibilityIdentifier("recall.search.query")
                .disableAutocorrection(true)
            if !model.request.query.isEmpty {
                Button {
                    model.request.query = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.quiet)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
            Divider().frame(height: 22).allowsHitTesting(false)
            Button(action: replay) {
                Image(systemName: "gobackward.30")
            }
            .buttonStyle(PanelIconButton())
            .disabled(model.search == nil)
            .help("Replay the last 30 seconds (⌥⌘R)")
            .accessibilityLabel("Replay the last 30 seconds")
            .accessibilityIdentifier("recall.search.replay")
            periodMenu
            filters
            Button(action: openSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(PanelIconButton())
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("recall.search.settings")
        }
        .padding(.leading, PanelMetrics.edge)
        .padding(.trailing, PanelMetrics.trailing)
        .frame(height: PanelMetrics.header)
        .background(PanelDragArea())
    }

    private var handle: some View {
        ZStack(alignment: .topTrailing) {
            PanelGrip(moved: moved)
                .frame(maxWidth: .infinity)
                .frame(height: PanelMetrics.grip)
                .padding(
                    .leading,
                    model.timeline == nil ? 0 : PanelMetrics.backCorner
                )
            HStack(spacing: PanelMetrics.tight) {
                if let settings = model.settings,
                    settings.cleaningUp || keepOpen.on && settings.page == nil
                {
                    Button(action: dismiss) { Image(systemName: "xmark") }
                        .buttonStyle(PanelIconButton())
                        .help("Close Quick Search (⌘W)")
                        .accessibilityLabel("Close Quick Search")
                        .modifier(ThemeWords())
                }
                KeepOpenToggle(
                    keepOpen: keepOpen,
                    flip: toggleKeepOpen ?? { keepOpen.on.toggle() }
                )
                .frame(width: PanelMetrics.control, height: PanelMetrics.control)
            }
            .padding(.top, (PanelMetrics.header - PanelMetrics.control) / 2)
            .padding(.trailing, PanelMetrics.edge)
        }
        .frame(height: PanelMetrics.header, alignment: .top)
    }

    private var periodMenu: some View {
        Menu {
            Picker("When", selection: $model.period) {
                ForEach(SearchPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "calendar")
                Text(model.period.rawValue)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(ThemeInk(role: model.period == .all ? .secondary : .accent))
        }
        .menuStyle(.borderlessButton)
        .modifier(ThemeMenu(isOn: model.period != .all))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose how far back to search")
        .accessibilityLabel("Time range, \(model.period.rawValue)")
        .accessibilityIdentifier("recall.search.period")
    }

    private var filters: some View {
        Menu {
            Picker("Source", selection: $model.request.kind) {
                Text("Screen and audio").tag(SearchKind.all)
                Text("Screen").tag(SearchKind.screen)
                Text("Audio").tag(SearchKind.audio)
            }
            Picker("App", selection: $model.request.app) {
                Text("Any app").tag(String?.none)
                ForEach(model.apps, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Speaker", selection: $model.request.speaker) {
                Text("Anyone").tag(String?.none)
                ForEach(model.speakers, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Search by", selection: $model.searchBy) {
                Text("Words and meaning").tag(Optional(SearchMode.hybrid))
                Text("Keywords").tag(Optional(SearchMode.keyword))
                Text("Phrase (consecutive words)").tag(SearchMode?.none)
                Text("Meaning").tag(Optional(SearchMode.meaning))
            }
            if model.filtered {
                Divider()
                Button("Reset filters", action: model.resetFilters)
            }
        } label: {
            Image(
                systemName: model.filtered
                    ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
            )
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(ThemeInk(role: model.filtered ? .accent : .secondary))
            .frame(width: PanelMetrics.control, height: PanelMetrics.control)
            .contentShape(Rectangle())
        }
        .pickerStyle(.menu)
        .menuStyle(.borderlessButton)
        .modifier(ThemeMenu(isOn: model.filtered))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Filter by source, app, speaker or search mode")
        .accessibilityLabel("Search filters")
        .onChange(of: model.request.kind) {
            if model.request.kind == .audio { model.request.app = nil }
            if model.request.kind == .screen { model.request.speaker = nil }
        }
        .onChange(of: model.request.app) {
            if model.request.app != nil && model.request.kind == .audio {
                model.request.kind = .all
            }
        }
        .onChange(of: model.request.speaker) {
            if model.request.speaker != nil && model.request.kind == .screen {
                model.request.kind = .all
            }
        }
    }

    private var activeFilters: some View {
        HStack(spacing: 8) {
            if model.period != .all { chip(model.period.rawValue) { model.period = .all } }
            if model.request.kind != .all {
                chip(model.request.kind.rawValue.capitalized) { model.request.kind = .all }
            }
            if let app = model.request.app { chip(app) { model.request.app = nil } }
            if let speaker = model.request.speaker { chip(speaker) { model.request.speaker = nil } }
            if model.request.mode != .hybrid {
                chip(model.searchBy?.rawValue.capitalized ?? "Phrase") { model.searchBy = .hybrid }
            }
            Spacer(minLength: 0)
            Button("Reset", action: model.resetFilters).modifier(ThemeLink())
        }
        .font(.callout).padding(.horizontal, PanelMetrics.edge).padding(.bottom, 12)
    }

    private func chip(_ name: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 5) {
                Text(name).lineLimit(1)
                Image(systemName: "xmark").font(.caption2)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(ThemeFill(plain: 0.14), in: Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel("Remove \(name)")
        .help("Remove \(name) filter")
    }

    @ViewBuilder private var content: some View {
        if let guidance = model.historyUnavailable {
            message("History unavailable", guidance, "lock")
        } else if model.search == nil && model.completed == nil {
            ProgressView("Opening history…").controlSize(.small).modifier(ThemeWords())
        } else if let error = model.error {
            message("Search unavailable", error, "exclamationmark.circle") {
                Button("Try Again", action: model.retry)
            }
        } else if model.loading, model.items.isEmpty {
            Color.clear
        } else if model.items.isEmpty {
            if model.request.phrase
                && model.request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                message(
                    "Enter a phrase",
                    "Search consecutive words in screen text or speech.",
                    "magnifyingglass"
                )
            } else if model.request.query.isEmpty && !model.filtered {
                message(
                    "No moments yet",
                    model.emptyAdvice,
                    "clock"
                )
            } else {
                message(
                    "No matches",
                    model.noMatchAdvice,
                    "magnifyingglass"
                ) {
                    if model.filtered {
                        Button("Remove Filters", action: model.resetFilters)
                    }
                }
            }
        } else {
            results
                .opacity(model.isCleared ? 0 : 1)
                .disabled(model.isCleared)
                .allowsHitTesting(!model.isCleared)
                .accessibilityHidden(model.isCleared)
        }
    }

    private func message(
        _ title: String,
        _ subtitle: String,
        _ icon: String,
        @ViewBuilder action: () -> some View = { EmptyView() }
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(subtitle)
        } actions: {
            action()
        }
        .modifier(ThemeWords())
    }

    private var results: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                SearchListHeader(
                    title: model.listTitle,
                    summary: marks.isDragging ? SearchSelectionBar.title(marks.summary) : nil,
                    offer: model.latestOffer,
                    busy: model.latestDemand != nil,
                    action: model.requestLatest
                )
                .modifier(ThemeWords())
                .padding(.horizontal, PanelMetrics.edge).padding(.top, PanelMetrics.gap)
                SearchResultsList(
                    marks: marks,
                    query: model.request.phrase ? "" : model.request.query,
                    cursor: model.selection,
                    completed: model.completed,
                    canInteract: { [weak model] in
                        guard let model else { return false }
                        return !model.listCovered && !model.searching
                    },
                    open: { index in
                        guard model.detail == nil, model.timeline == nil else { return }
                        model.pick(index)
                        model.open()
                    },
                    focus: { model.pick($0) },
                    reachedRow: { index in
                        model.reachedRow(index)
                        actions.reachedRow(index)
                    },
                    pictures: model.search.map { search in
                        model.showPictures(from: search.context)
                    },
                    loadsPictures: !model.loading || model.held != nil,
                    concealed: model.isCleared,
                    commands: SearchRowCommands(
                        showInTimeline: { model.openTimeline(at: $0) },
                        copy: { model.copyText(at: $0) }
                    ),
                    trailer: model.showsMore ? AnyView(more) : nil,
                    trailerHeight: 44
                )
                .opacity(slow && model.searching ? 0.45 : 1)
            }
            if SearchSelectionBar.isShown(marks, notice: marks.withdrawnNotice) {
                Divider()
                SearchSelectionBar(marks: marks, actions: actions, notice: marks.withdrawnNotice) {
                    model.search.flatMap {
                        marks.handoff(context: $0.context, canAccess: canAccess)
                    }
                }
                .modifier(ThemeWords())
            }
        }
    }

    private var more: some View {
        HStack(spacing: 8) {
            if let pageError = model.pageError {
                Text(pageError).foregroundStyle(.quiet).lineLimit(1)
                Button("Try again", action: model.retryPage).modifier(ThemeLink())
            } else if model.loadingMore || model.pageDemand != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Loading more results")
            } else {
                Button("Show more", action: model.retryPage).modifier(ThemeLink())
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityIdentifier("recall.search.more")
    }

    private var footer: some View {
        HStack(spacing: PanelMetrics.gap) {
            Button(action: openMenu) {
                HStack(spacing: 5) {
                    if model.systemAudioWarning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(
                            ThemeInk(role: .warning)
                        )
                        Text("Check audio").fontWeight(.medium)
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("Recall").fontWeight(.medium)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Recall menu")
            .accessibilityHint(model.systemAudioWarning ?? "")
            .accessibilityIdentifier("recall.search.menu")
            .help(model.systemAudioWarning ?? "Recording controls and settings")
            if model.paused {
                Label("Paused", systemImage: "pause.circle.fill")
            }
            if let issue = model.shortcutIssue {
                Label(issue, systemImage: "keyboard.badge.exclamationmark")
                    .lineLimit(1).help(issue)
            }
            if let note = model.note, !model.searching, !model.items.isEmpty, !model.onlyNearest {
                Text(note).lineLimit(1).help(note)
            }
            Spacer(minLength: 6)
            let marking = !marks.selection.isEmpty && !model.searching
            if !model.items.isEmpty && !model.searching {
                ViewThatFits(in: .horizontal) {
                    hints(extend: true)
                    hints(extend: false)
                }
            }
            Button {
                if !marking || !marks.escape() { dismiss() }
            } label: {
                hint("esc", marking ? "Clear" : "Close")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(marking ? "Clear selection" : "Close search")
            .help(marking ? "Clear selection (Escape)" : "Close Quick Search (Escape)")
        }
        .font(.system(size: 12))
        .foregroundStyle(.quiet)
        .padding(.horizontal, PanelMetrics.edge).frame(height: 40)
    }

    private func hints(extend: Bool) -> some View {
        HStack(spacing: PanelMetrics.gap) {
            if extend {
                hint("↑ ↓", "Select")
                hint("⇧ ↑ ↓", "Extend")
            }
            command("⌘C", copyTitle, "Copy text") {
                model.copyText()
            }
            command("⌘R", "Timeline", "Show in Timeline") { model.openTimeline() }
            command("↩", "Open", "Open moment", action: model.open)
        }
    }

    private var copyTitle: String {
        guard let copied = model.copied else { return "Copy" }
        return copied.worked ? "Copied" : copied.text
    }

    private func command(
        _ key: String,
        _ title: String,
        _ label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { hint(key, title) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .help(label)
    }

    private func hint(_ key: String, _ title: String) -> some View {
        HStack(spacing: 5) {
            Text(key).font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 5).frame(height: 18)
                .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            Text(title)
        }
        .fixedSize()
        .frame(minHeight: PanelMetrics.control)
        .contentShape(Rectangle())
    }
}

private struct SearchTurn: Equatable {
    let request: SearchRequest
    let attempt: Int
}

extension EnvironmentValues {
    @Entry var panelMoved: () -> Void = {}
}

struct PanelDragArea: NSViewRepresentable {
    var help: String?

    func makeNSView(context: Context) -> PanelGrip.Mover {
        let view = PanelGrip.Mover()
        view.setAccessibilityElement(false)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PanelGrip.Mover, context: Context) {
        view.moved = context.environment.panelMoved
        view.toolTip = help
    }
}

struct PanelGrip: NSViewRepresentable {
    let moved: () -> Void

    final class Handle: Mover {}

    class Mover: NSView {
        var moved: () -> Void = {}
        private var start: (pointer: NSPoint, origin: NSPoint)?

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            NSApplication.shared.preventWindowOrdering()
            guard let window else { return }
            start = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let start else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(
                NSPoint(
                    x: start.origin.x + pointer.x - start.pointer.x,
                    y: start.origin.y + pointer.y - start.pointer.y
                )
            )
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            moved()
        }
    }

    func makeNSView(context: Context) -> Handle {
        let view = Handle()
        view.moved = moved
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        view.setAccessibilityLabel("Move Quick Search")
        view.setAccessibilityIdentifier("recall.search.grip")
        return view
    }

    func updateNSView(_ view: Handle, context: Context) {
        view.moved = moved
    }
}

struct KeepOpenToggle: NSViewRepresentable {
    @ObservedObject var keepOpen: KeepOpen
    let flip: () -> Void

    final class Toggle: NSButton {
        var flip: () -> Void = {}

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }

        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            NSApplication.shared.preventWindowOrdering()
            super.mouseDown(with: event)
        }

        @objc func toggled() {
            flip()
        }
    }

    func makeNSView(context: Context) -> Toggle {
        let view = Toggle()
        view.setButtonType(.pushOnPushOff)
        view.isBordered = false
        view.imagePosition = .imageOnly
        view.refusesFirstResponder = true
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            view.setContentHuggingPriority(.defaultLow, for: axis)
            view.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        view.target = view
        view.action = #selector(Toggle.toggled)
        view.setAccessibilityIdentifier("recall.search.keepOpen")
        update(view, context.environment.glass)
        return view
    }

    func updateNSView(_ view: Toggle, context: Context) {
        update(view, context.environment.glass)
    }

    private func update(_ view: Toggle, _ glass: GlassLook?) {
        let on = keepOpen.on
        view.flip = flip
        view.state = on ? .on : .off
        view.image = NSImage(
            systemSymbolName: on ? "pin.fill" : "pin.slash",
            accessibilityDescription: nil
        )?
        .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        view.contentTintColor =
            glass.map { NSColor(GlassLook.color(on ? $0.accent : $0.smallText)) }
            ?? (on ? RecallPalette.accentColor : .secondaryLabelColor)
        view.setAccessibilityLabel(on ? "Unpin Quick Search" : "Pin Quick Search")
        view.setAccessibilityValue(on ? "Pinned" : "Unpinned")
        view.toolTip =
            on
            ? "Pinned. Click to unpin so Quick Search closes when you click elsewhere. This does not save a recording."
            : "Unpinned. Click to pin so Quick Search stays open when you click elsewhere. This does not save a recording."
        view.setAccessibilityHelp(view.toolTip)
    }
}
