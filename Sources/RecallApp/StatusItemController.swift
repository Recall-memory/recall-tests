import AppKit
import RecallAudio
import RecallCore

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let renderer: StatusMenuRenderer
    private var state = MenuState()
    private var lastIcon: StatusIconModel?
    private var watchedWindow: NSWindow?
    private var occlusionWatch: NSObjectProtocol?
    weak var audio: AudioRecorder?
    var onShownChange: (Bool) -> Void = { _ in }
    var meetingNeedsLock: () -> Bool = { false }
    var pictureRange: () -> PictureRangeState = { PictureRangeState() }

    init(onAction: @escaping (MenuAction) -> Void) {
        renderer = StatusMenuRenderer(onAction: onAction)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.setAccessibilityTitle("Recall")
        show(state)
    }

    var isShown: Bool {
        guard item.isVisible, let window = item.button?.window else { return false }
        return MenuBarItemPlace.isShown(
            windowVisible: window.isVisible,
            occlusionVisible: window.occlusionState.contains(.visible),
            frame: window.frame,
            screens: NSScreen.screens.map(\.frame)
        )
    }

    func watchWhetherShown() {
        guard let window = item.button?.window, window !== watchedWindow else { return }
        if let occlusionWatch {
            NotificationCenter.default.removeObserver(occlusionWatch)
        }
        watchedWindow = window
        occlusionWatch = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onShownChange(self.isShown)
            }
        }
    }

    func show(_ newState: MenuState) {
        state = newState
        let label = newState.updateView?.activityLabel
        if updateLabel != label {
            updateLabel = label
            updateActivity()
        }
        let icon = StatusIconModel(state: newState)
        guard icon != lastIcon, let button = item.button else { return }
        lastIcon = icon
        button.image = StatusIconImage.make(icon)
        button.toolTip = icon.tooltip
        button.setAccessibilityLabel(icon.tooltip)
    }

    private var marker: ContextRangeMenu = .off
    private var updateLabel: String?

    func updateMarker(_ newValue: ContextRangeMenu) {
        guard marker != newValue else { return }
        marker = newValue
        updateActivity()
    }

    private var meeting = MeetingStatus()

    func updateMeeting(_ status: MeetingStatus) {
        meeting = status
        updateActivity()
    }

    private func updateActivity() {
        var labels: [String] = []
        if meeting.active != nil { labels.append("Notes") }
        if marker == .marking { labels.append("Marking") }
        if let updateLabel { labels.append(updateLabel) }
        item.button?.title = labels.isEmpty ? "" : " " + labels.joined(separator: " · ")
        item.button?.setAccessibilityValue(labels.joined(separator: ", "))
    }

    func flash() {
        item.button?.highlight(true)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.item.button?.highlight(false)
        }
    }

    func present(in window: NSWindow) {
        guard let view = window.contentView, window.isKeyWindow else { return }
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 16, y: view.isFlipped ? view.bounds.height - 38 : 38),
            in: view
        )
    }

    func cancelMenu() {
        menu.cancelTracking()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        var shown = state
        shown.contextRange = marker
        shown.meeting = meeting
        shown.meetingNeedsLock = meetingNeedsLock()
        shown.pictureRange = pictureRange()
        shown.frontApp = Self.frontApp()
        shown.lastMicEnd = audio?.lastSavedMicrophoneEnd
        renderer.populate(menu, state: shown)
    }

    private static func frontApp() -> FrontApp? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            let bundleID = app.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier
        else { return nil }
        return FrontApp(name: app.localizedName ?? bundleID, bundleID: bundleID)
    }
}

@MainActor
final class StatusMenuRenderer: NSObject {
    static let closeMessageFirst = "Close Recall’s open message to use the rest"

    private let onAction: (MenuAction) -> Void
    private let isMessageOpen: @MainActor () -> Bool
    private let showMessage: @MainActor () -> Void

    init(
        onAction: @escaping (MenuAction) -> Void,
        isMessageOpen: @escaping @MainActor () -> Bool = { NSApp?.modalWindow != nil },
        showMessage: @escaping @MainActor () -> Void = {
            NSApp?.modalWindow?.orderFrontRegardless()
        }
    ) {
        self.onAction = onAction
        self.isMessageOpen = isMessageOpen
        self.showMessage = showMessage
    }

    @objc func worksWhenModal() -> Bool { true }

    private func isAvailable(_ action: MenuAction) -> Bool {
        action.worksBehindMessage || !isMessageOpen()
    }

    func populate(_ menu: NSMenu, state: MenuState) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        menu.minimumWidth = 304
        for entry in MenuModel.entries(for: state) {
            let item = makeItem(entry)
            menu.addItem(item)
            if menu.numberOfItems == 1 {
                let symbol =
                    switch state.phase {
                    case .paused, .away, .asleep: "pause.circle"
                    case .needsPermission, .error: "exclamationmark.triangle"
                    case .recording:
                        state.permissionProblem == nil
                            ? "record.circle" : "exclamationmark.triangle"
                    case .starting, .upgrading: "clock"
                    }
                item.image = image(symbol)
                if isMessageOpen() { menu.addItem(makeItem(.info(Self.closeMessageFirst))) }
            }
        }
    }

    private func image(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    private func makeItem(_ entry: MenuEntry) -> NSMenuItem {
        switch entry {
        case .separator:
            return .separator()
        case .submenu(let title, let entries):
            let submenu = NSMenu(title: title)
            submenu.autoenablesItems = false
            for entry in entries {
                submenu.addItem(makeItem(entry))
            }
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if case .button(let first) = entries.first {
                switch first.action {
                case .control(.pauseFor): parent.image = image("clock")
                case .setAppHide(let app, _):
                    parent.image = image("eye.slash")
                    parent.title = app.compactHideTitle
                    submenu.title = parent.title
                    parent.toolTip =
                        "Hide screen data for \(app.name) from AI. " + FrontApp.sharingScope
                    parent.setAccessibilityLabel("Hide screen data for \(app.name) from AI")
                    parent.setAccessibilityHelp(parent.toolTip)
                case .deleteLast: parent.image = image("trash")
                default: break
                }
            }
            parent.submenu = submenu
            let onlyLists = entries.allSatisfy {
                if case .info = $0 { true } else { false }
            }
            parent.isEnabled = onlyLists || submenu.items.contains { $0.isEnabled }
            return parent
        case .info(let text):
            let line = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            line.isEnabled = false
            return line
        case .button(let button):
            let line = NSMenuItem(
                title: button.title,
                action: #selector(clicked),
                keyEquivalent: ""
            )
            switch button.action {
            case .openSearchPage: line.image = image("magnifyingglass")
            case .openRecentReplay: line.image = image("gobackward.30")
            case .pinFrontWindow: line.image = image("pin")
            case .stopSharingPictures: line.image = image("stop.circle")
            case .control(.pause): line.image = image("pause")
            case .control(.resume): line.image = image("play")
            case .openSettings, .chooseUpdates: line.image = image("gearshape")
            case .settings, .explainOtherCopy:
                line.image = image("exclamationmark.triangle")
            case .finishSetup: line.image = image("checklist")
            case .retry: line.image = image("arrow.clockwise")
            case .quit: line.image = image("power")
            default: break
            }
            line.target = self
            line.representedObject = button.action
            line.state = button.isChecked ? .on : .off
            line.isEnabled = button.isEnabled && isAvailable(button.action)
            if let shortcut = button.shortcut {
                line.keyEquivalent = shortcut.menuKey
                line.keyEquivalentModifierMask = Self.modifiers(of: shortcut)
            }
            return line
        }
    }

    @objc private func clicked(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? MenuAction else { return }
        guard isAvailable(action) else { return showMessage() }
        onAction(action)
    }

    private static func modifiers(of combo: HotKeyCombo) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if combo.control { flags.insert(.control) }
        if combo.option { flags.insert(.option) }
        if combo.command { flags.insert(.command) }
        if combo.shift { flags.insert(.shift) }
        return flags
    }
}
