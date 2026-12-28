import AppKit
import Combine
import Observation
import RecallCore
import RecallKit
import RecallStorage

@MainActor
final class OwnWindowScene {
    static let margin: TimeInterval = 8

    var recorder: OwnWindowRecorder? {
        didSet {
            recorder?.setMarking(marking)
            refresh()
        }
    }
    var isFocused: @MainActor (NSWindow) -> Bool = {
        $0.isVisible && $0.isKeyWindow && NSApp.isActive && $0.attachedSheet == nil
            && NSApp.modalWindow == nil
    }
    private weak var panel: SearchPanelController?
    private weak var followed: SearchPanelModel?
    private var changes: AnyCancellable?
    private var isScheduled = false
    private var tracking = 0
    private var marking = false
    private var isOff = false
    private var recordsMore = false
    private var missedPictures = false

    func attach(to panel: SearchPanelController) {
        self.panel = panel
        panel.windowChanged = { [weak self] in self?.refresh() }
    }

    func setMarking(_ marking: Bool) {
        self.marking = marking
        recorder?.setMarking(marking)
    }

    func follow(_ control: RecordingState) {
        recorder?.follow(control)
        isOff = control.ownWindows == .off
        let recordedMore = recordsMore
        recordsMore = control.ownWindowsMore
        if recordsMore != recordedMore || (!isOff && missedPictures) { refresh() }
    }

    func refresh() {
        guard let recorder else { return }
        missedPictures = false
        if followed !== panel?.model {
            followed = panel?.model
            changes = panel?.model.map { model in
                model.objectWillChange.map { false }
                    .merge(with: model.picturesChange.map { true })
                    .sink { [weak self] in $0 ? self?.picturesChange() : self?.contentChanges() }
            }
        }
        tracking += 1
        let current = tracking
        let (view, waits) = withObservationTracking {
            (shownView(), isWaiting())
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.tracking == current else { return }
                self.contentChanges()
            }
        }
        if waits { recorder.hold() } else { recorder.show(view) }
    }

    private func isWaiting() -> Bool {
        guard let window = panel?.window, let model = panel?.model, isFocused(window) else {
            return false
        }
        return Self.waits(for: model)
    }

    static func waits(for model: SearchPanelModel) -> Bool {
        guard model.settings == nil else { return false }
        if let timeline = model.timeline {
            let player = timeline.player
            return !timeline.isRecent && !player.playing
                && (player.frameLoading || player.isFindingNeighbors)
        }
        guard model.detail != nil else {
            return model.showsOlderResults
        }
        guard let player = model.detailPlayer else { return true }
        return !player.playing && (player.frameLoading || player.loading)
    }

    private func picturesChange() {
        guard isOff else {
            contentChanges()
            return
        }
        recorder?.hold()
        missedPictures = true
    }

    private func contentChanges() {
        recorder?.hold()
        guard !isScheduled else { return }
        isScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                self?.isScheduled = false
                self?.refresh()
            }
        }
    }

    private func shownView() -> OwnWindowView? {
        guard let window = panel?.window, let model = panel?.model, isFocused(window),
            window.windowNumber > 0
        else { return nil }
        return Self.view(of: model, windowID: UInt32(window.windowNumber), more: recordsMore)
    }

    static func view(
        of model: SearchPanelModel,
        windowID: UInt32,
        more: Bool = false
    ) -> OwnWindowView? {
        if let settings = model.settings {
            return view(of: settings, windowID: windowID, more: more)
        }
        if let timeline = model.timeline { return view(of: timeline, windowID: windowID) }
        if let item = model.detail {
            guard let player = model.detailPlayer else { return nil }
            return view(of: item, player: player, windowID: windowID)
        }
        guard !model.showsOlderResults else { return nil }
        let items = model.items
        guard !(more && growsByItself(model)) else { return nil }
        guard vouches(for: model.request.app, in: items) else { return nil }
        var lines = ["Quick Search", model.listTitle]
        let query = model.request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { lines.append("Search: \(query)") }
        lines += items.map(line)
        return view(
            windowID: windowID,
            title: "Quick Search",
            lines: lines,
            items: items,
            frames: items.isEmpty ? [] : model.pictures?.frames ?? []
        )
    }

    static func records(_ section: SettingsSection, more: Bool) -> Bool {
        switch section {
        case .recording, .sound, .aiApps, .theme, .shortcuts, .storage, .general, .permissions,
            .developer:
            true
        case .diagnostics:
            more
        case .hiddenApps:
            more
        case .cloudApps, .neverRecorded:
            false
        }
    }

    private static func view(
        of settings: SettingsModel,
        windowID: UInt32,
        more: Bool
    ) -> OwnWindowView? {
        let section = settings.section
        guard settings.page == nil, settings.query.isEmpty, !settings.isTyping,
            records(section, more: more),
            ![.recording, .sound].contains(section) || settings.meetings?.status.offer == nil
        else { return nil }
        var lines = ["Settings", section.rawValue]
        lines.append(section.purpose(savesEveryWindow: settings.state.videoShowsEveryWindow))
        if section == .recording {
            if settings.state.recordsPrivateWindows != nil {
                lines += RecordChoiceWords.lines(for: settings.state)
            }
            lines.append(
                "\(OwnWindowRecording.settingsTitle): \(settings.state.control.ownWindows.title)"
            )
        }
        let entries: [MenuEntry] =
            section == .diagnostics ? [.info(settings.state.stateLine)] : settings.entries
        for entry in entries {
            switch entry {
            case .info(let text): lines.append(text)
            case .button(let button):
                lines.append(button.isChecked ? "\(button.title): on" : button.title)
            case .submenu(let title, let entries):
                lines.append(title)
                if settings.isMoreOpen { lines += SettingsMore.lines(in: entries) }
            case .separator: break
            }
        }
        if section == .hiddenApps {
            lines += settings.hiddenApps.map {
                "\(FrontApp.name(of: $0.bundleID)): \($0.expiryLabel)"
            }
        }
        var view = view(
            windowID: windowID,
            title: "Settings: \(section.rawValue)",
            lines: lines
        )
        view.needsMore = !records(section, more: false)
        return view
    }

    private static func view(of timeline: TimelineSession, windowID: UInt32) -> OwnWindowView? {
        let player = timeline.player
        guard !timeline.isRecent, player.localPicture == nil, !player.playing, !player.frameLoading,
            player.sound != .asking
        else { return nil }
        let items = player.around == nil ? timeline.items : player.neighborhood ?? []
        guard !items.isEmpty else { return nil }
        let periods = TimelineSelection.periods(from: items)
        guard periods.rejected == 0 else { return nil }
        let spans = TimelineSelection(periods: periods.kept).stretches.map {
            $0.start.addingTimeInterval(-margin)...$0.end.addingTimeInterval(margin)
        }
        return view(
            windowID: windowID,
            title: "Timeline",
            lines: ["Timeline"] + items.map(line),
            items: items,
            spans: spans,
            frames: player.frame.map { [$0.record] } ?? []
        )
    }

    private static func view(
        of item: SearchItem,
        player: MomentDetailModel,
        windowID: UInt32
    ) -> OwnWindowView? {
        guard let snapshot = player.snapshot, player.localPicture == nil, !player.playing,
            !player.frameLoading, player.sound != .asking
        else { return nil }
        var lines = ["Opened memory", line(item)]
        switch item.source {
        case .screen(let moment): lines.append(moment.text)
        case .audio(let record): lines.append(record.text)
        }
        var view = view(
            windowID: windowID,
            title: "Opened memory",
            lines: lines,
            items: [item],
            frames: [player.frame, player.screenFrame?.record].compactMap { $0 }
        )
        view.moments += snapshot.moments
        view.transcripts += snapshot.transcripts
        return view
    }

    private static func view(
        windowID: UInt32,
        title: String,
        lines: [String],
        items: [SearchItem] = [],
        spans: [ClosedRange<Date>] = [],
        frames: [FrameRecord] = []
    ) -> OwnWindowView {
        var view = OwnWindowView(
            windowID: windowID,
            title: title,
            text: lines.filter { !$0.isEmpty }.joined(separator: "\n"),
            spans: spans,
            frames: frames
        )
        for item in items {
            switch item.source {
            case .screen(let moment): view.moments.append(moment)
            case .audio(let record): view.transcripts.append(record)
            }
        }
        return view
    }

    private static func growsByItself(_ model: SearchPanelModel) -> Bool {
        SearchPanelModel.isLatest(model.request)
            && model.items.contains {
                guard case .screen(let moment) = $0.source else { return false }
                return OwnApp.isRecall(moment.bundleID)
            }
    }

    static func vouches(for app: String?, in items: [SearchItem]) -> Bool {
        app == nil
            || items.contains {
                if case .screen = $0.source { true } else { false }
            }
    }

    private static func line(_ item: SearchItem) -> String {
        let time = item.time.formatted(date: .abbreviated, time: .standard)
        let name =
            switch item.source {
            case .screen(let moment): "\(moment.appName) · \(moment.windowTitle)"
            case .audio(let record): record.speaker ?? "Audio"
            }
        return "\(time) · \(name)\n\(item.snippet)"
    }
}

extension OwnWindowRecording {
    static let settingsTitle = "Record Recall’s Own Windows"
    static let settingsNote =
        "Saves Quick Search, opened memories, the Timeline and most Settings pages as pictures and text while one is in front. Deleting anything also deletes every recording of a Recall window made since then."
    static let settingsDetails =
        "Recall leaves a window out when it shows text or an app you excluded or hid from AI apps, an older picture that may show a private window or a site you excluded since, or a picture with no saved list of its apps. Search results, opened memories and timelines with pictures need Steady Video Sampling to have been on when they were recorded. Menus, dialogs, approvals, Never Recorded, Cloud AI Apps, Remote MCP and Replay are never recorded. Record More of Recall’s Windows adds some of what is left out."

    var title: String {
        switch self {
        case .off: "Off"
        case .whileMarking: "While Marking"
        case .always: "Always"
        }
    }
}
