import AppKit
import RecallKit
import RecallStorage
import SwiftUI

@MainActor
final class KeepOpen: ObservableObject {
    @Published var on = false
}

struct PanelDisplay: Equatable {
    let id: CGDirectDisplayID
    let visible: NSRect
    let frame: NSRect

    init(id: CGDirectDisplayID, visible: NSRect, frame: NSRect? = nil) {
        self.id = id
        self.visible = visible
        self.frame = frame ?? visible
    }

    @MainActor
    init?(_ screen: NSScreen) {
        guard
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                as? NSNumber
        else { return nil }
        self.init(id: number.uint32Value, visible: screen.visibleFrame, frame: screen.frame)
    }

    static func under(_ point: NSPoint, in displays: [PanelDisplay]) -> PanelDisplay? {
        displays.first { $0.frame.contains(point) } ?? nearest(point, in: displays)
    }

    static func nearest(_ point: NSPoint, in displays: [PanelDisplay]) -> PanelDisplay? {
        func gap(_ rect: NSRect) -> CGFloat {
            let x = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let y = max(rect.minY - point.y, 0, point.y - rect.maxY)
            return x * x + y * y
        }
        return displays.min { gap($0.visible) < gap($1.visible) }
    }
}

@MainActor
struct PanelPlaces {
    static let size = NSSize(width: 720, height: 490)
    static let least = NSSize(width: 620, height: 360)

    private(set) var centers: [CGDirectDisplayID: NSPoint] = [:]

    func opening(on display: PanelDisplay) -> NSRect {
        let visible = display.visible
        let center =
            centers[display.id]
            ?? NSPoint(
                x: visible.midX,
                y: visible.maxY - Self.size.height / 2 - (visible.height - Self.size.height) * 0.32
            )
        return Self.place(Self.size, around: center, within: visible)
    }

    static func place(_ size: NSSize, around center: NSPoint, within visible: NSRect) -> NSRect {
        let width = min(size.width, max(0, visible.width - 20))
        let height = min(size.height, max(0, visible.height - 20))
        let x = min(max(center.x - width / 2, visible.minX + 10), visible.maxX - 10 - width)
        let y = min(max(center.y - height / 2, visible.minY + 10), visible.maxY - 10 - height)
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    static func fitted(_ frame: NSRect, among displays: [PanelDisplay]) -> (
        frame: NSRect, display: PanelDisplay
    )? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        guard let display = PanelDisplay.under(center, in: displays) else { return nil }
        return (Self.place(frame.size, around: center, within: display.visible), display)
    }

    mutating func remember(_ frame: NSRect, on display: PanelDisplay) {
        centers[display.id] = NSPoint(x: frame.midX, y: frame.midY)
    }
}

@MainActor
final class SearchPanelController: NSObject, NSWindowDelegate {
    var openSettings: () -> Void = {}
    var windowChanged: @MainActor () -> Void = {}
    var openMenu: ((NSWindow) -> Void)?
    var recentOpened: @MainActor (SearchPanelModel, TimelineSession) -> Void = { _, _ in }
    var timelineOpened: @MainActor (SearchPanelModel, TimelineSession) -> Void = { _, _ in }
    var actions: @MainActor (SearchPanelModel) -> SearchSelectionActions = { model in
        SearchSelectionActions(viewTimeline: { [weak model] selected in
            model?.showTimeline(selected.items, canAccess: selected.canAccess)
        })
    }
    var displays: @MainActor () -> [PanelDisplay] = {
        NSScreen.screens.compactMap(PanelDisplay.init)
    }
    var hasModalWindow: @MainActor () -> Bool = { NSApp.modalWindow != nil }
    var frontmost: @MainActor () -> NSRunningApplication? = {
        NSWorkspace.shared.frontmostApplication
    }
    var isTyping: @MainActor (NSWindow?) -> Bool = {
        ($0?.firstResponder as? NSTextView)?.isFieldEditor == true
    }
    var pointer: @MainActor () -> NSPoint = { NSEvent.mouseLocation }
    var present: @MainActor (NSWindow) -> Void = { AskedWindow.show($0) }
    var presentQuietly: @MainActor (NSWindow) -> Void = { AskedWindow.showQuietly($0) }
    var restore: @MainActor (NSRunningApplication) -> Void = { $0.activate(options: []) }
    var typing: @MainActor (NSWindow?) -> SearchTyping = {
        guard let editor = SearchPanelController.editor(in: $0) else { return .none }
        return editor.hasMarkedText() ? .composing(editor.string) : .text(editor.string)
    }
    var hasKeys: @MainActor (NSWindow) -> Bool = { $0.isKeyWindow }
    var ownWindows: @MainActor () -> [NSWindow] = { NSApp.windows }
    private(set) var cleanupClose: Task<Void, Never>?
    let keepOpen = KeepOpen()
    private(set) var window: SearchWindow?
    private(set) var model: SearchPanelModel?
    private(set) var places = PanelPlaces()
    private var canAccess: (@MainActor (CaptureContext) -> Bool)?
    static let memory: TimeInterval = 300
    var clock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var left: (search: SearchPanelModel.Kept, at: TimeInterval)?
    private var previous: NSRunningApplication?
    private var watchers: [(NotificationCenter, any NSObjectProtocol)] = []

    func prepare(
        search: PanelSearch?,
        state: MenuState,
        settings: SettingsModel? = nil
    ) -> SearchPanelModel? {
        guard settings?.cleaningUp == true || (!state.isAway && !state.isAsleep) else { return nil }
        if let model {
            if let settings {
                model.showSettings(settings, starting: false)
            } else if model.settings != nil {
                model.returnToSearch()
            } else if !keepOpen.on {
                model.back()
            }
            model.presented()
            return model
        }
        let model = SearchPanelModel()
        model.timelineOpened = { [weak self, weak model] session in
            guard let self, let model else { return }
            timelineOpened(model, session)
        }
        if settings == nil, let left, clock() - left.at < Self.memory {
            model.resume(left.search)
        }
        left = nil
        model.shortcutIssue = state.searchShortcutIssue
        model.update(state, search: search)
        if let settings { model.showSettings(settings, starting: true) }
        self.model = model
        return model
    }

    func show(
        search: PanelSearch?,
        state: MenuState,
        settings: SettingsModel? = nil,
        asked: Bool = true,
        canAccess: @escaping @MainActor (CaptureContext) -> Bool
    ) {
        guard let model = prepare(search: search, state: state, settings: settings) else { return }
        let present = asked ? self.present : self.presentQuietly
        settings?.pageChanged = { [weak self] in
            self?.place()
            self?.windowChanged()
        }
        if window?.isKeyWindow == true { settings?.refresh() }
        place()
        if let window {
            present(window)
            windowChanged()
            return
        }
        if let front = frontmost(),
            front != NSRunningApplication.current
        {
            previous = front
        }
        self.canAccess = canAccess
        let window = makeWindow(model, canAccess: canAccess)
        self.window = window
        if let display = PanelDisplay.under(pointer(), in: displays()) {
            window.setFrame(places.opening(on: display), display: false)
        }
        watch()
        place()
        present(window)
        windowChanged()
    }

    private func makeWindow(
        _ model: SearchPanelModel,
        canAccess: @escaping @MainActor (CaptureContext) -> Bool
    ) -> SearchWindow {
        let window = SearchWindow(
            contentRect: NSRect(origin: .zero, size: PanelPlaces.size),
            styleMask: [.borderless, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        window.model = model
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = false
        window.hasShadow = true
        window.isRestorable = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = false
        window.delegate = self
        window.keys = { [weak self] key, flags in self?.handle(key, flags) ?? false }
        window.suppressRepeat = { [weak self] code in self?.suppressRepeat(code) ?? false }
        let host = NSHostingView(
            rootView: content(model, in: window, canAccess: canAccess)
        )
        host.sizingOptions = []
        window.contentView = host
        window.showsPage = onPage
        dress(window)
        return window
    }

    private func replaceWindow() {
        guard let model, let old = window, old.showsPage != onPage, let canAccess else { return }
        let new = makeWindow(model, canAccess: canAccess)
        new.appearance = old.appearance
        new.continuePress(from: old)
        new.setFrame(old.frame, display: false)
        window = new
        if old.isVisible {
            if old.isKeyWindow {
                new.makeKeyAndOrderFront(nil)
            } else {
                new.order(.above, relativeTo: old.windowNumber)
            }
        }
        retire(old)
    }

    private func retire(_ window: NSWindow) {
        window.delegate = nil
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private var onPage: Bool { model?.settings?.page != nil }
    var hasCoveredPage: Bool { onPage && window?.isKeyWindow == false }

    private func dress(_ window: NSWindow) {
        window.title = onPage ? "Remote MCP" : "Recall Search"
        window.level = onPage ? .normal : .floating
        window.collectionBehavior =
            onPage
            ? [.moveToActiveSpace, .fullScreenAuxiliary]
            : [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        window.contentMinSize = onPage ? PanelPlaces.size : PanelPlaces.least
    }

    private func place() {
        replaceWindow()
        guard let window else { return }
        dress(window)
        let least = window.contentMinSize
        let size = window.frame.size
        guard onPage, size.width < least.width || size.height < least.height,
            let display = PanelDisplay.under(
                NSPoint(x: window.frame.midX, y: window.frame.midY),
                in: displays()
            )
        else { return }
        window.setFrame(
            PanelPlaces.place(
                NSSize(width: max(size.width, least.width), height: max(size.height, least.height)),
                around: NSPoint(x: window.frame.midX, y: window.frame.midY),
                within: display.visible
            ),
            display: true
        )
    }

    private func watch() {
        let local = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        watchers = [
            (
                local,
                local.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.fit(remember: false) }
                }
            ),
            (
                local,
                local.addObserver(
                    forName: NSWindow.didBecomeKeyNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] note in
                    guard let other = note.object as? NSWindow else { return }
                    MainActor.assumeIsolated { self?.yieldToSetupWindow(other) }
                }
            ),
            (
                workspace,
                workspace.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] note in
                    let app =
                        note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    MainActor.assumeIsolated { self?.activated(app) }
                }
            ),
        ]
    }

    func yieldToSetupWindow(_ other: NSWindow) {
        guard let window, window !== other, keepOpen.on, model?.settings != nil,
            other.level == .normal, other.styleMask.contains(.titled)
        else { return }
        window.level = .normal
        if window.isVisible, other.isVisible {
            window.order(.below, relativeTo: other.windowNumber)
        }
    }

    func activated(_ app: NSRunningApplication?) {
        guard window != nil, let app, app != NSRunningApplication.current else { return }
        if !onPage { window?.level = .floating }
        previous = app
    }

    func toggleKeepOpen() {
        keepOpen.on.toggle()
        if !keepOpen.on, !onPage, let window, !window.isKeyWindow { dismiss() }
    }

    func fit(remember: Bool) {
        guard let window, let fitted = PanelPlaces.fitted(window.frame, among: displays()) else {
            return
        }
        if fitted.frame != window.frame { window.setFrame(fitted.frame, display: true) }
        if remember { places.remember(fitted.frame, on: fitted.display) }
    }

    func showRecent(
        search: PanelSearch?,
        state: MenuState,
        canAccess: @escaping @MainActor (CaptureContext) -> Bool
    ) {
        if window != nil, let model {
            model.returnToSearch()
            window.map(present)
        } else {
            show(search: search, state: state, canAccess: canAccess)
        }
        enterRecent()
    }

    func enterRecent() {
        guard let model else { return }
        let shown = model.timeline
        guard let session = model.showRecent(), session !== shown else { return }
        recentOpened(model, session)
    }

    func content(
        _ model: SearchPanelModel,
        in window: NSWindow,
        canAccess: @escaping @MainActor (CaptureContext) -> Bool
    ) -> SearchPanelView {
        model.access = { [weak self, weak window, weak model] in
            guard let window, window === self?.window, window.isVisible,
                let context = model?.search?.context
            else { return false }
            return canAccess(context)
        }
        return SearchPanelView(
            model: model,
            marks: model.marks,
            canAccess: { [weak self, weak window] context in
                guard let window, window === self?.window, window.isVisible else {
                    return false
                }
                return canAccess(context)
            },
            dismiss: { [weak self] in self?.dismiss(restore: true) },
            openSettings: { [weak self] in self?.openSettings() },
            openMenu: { [weak self, weak window] in
                guard let self, let window, window === self.window else { return }
                self.openMenu?(window)
            },
            actions: actions(model),
            replay: { [weak self] in self?.enterRecent() },
            keepOpen: keepOpen,
            toggleKeepOpen: { [weak self] in self?.toggleKeepOpen() },
            moved: { [weak self] in self?.fit(remember: true) }
        )
    }

    func sessionEnded() {
        guard model?.settings?.cleaningUp != true else { return }
        dismiss()
    }

    func update(_ state: MenuState, away: Bool, search: PanelSearch?) {
        if away || state.isAway || state.isAsleep || state.openFailure != nil { left = nil }
        guard let model, model.settings?.cleaningUp != true else { return }
        let closed = model.search != nil && (!state.isDatabaseOpen || state.openFailure != nil)
        if away || state.isAway || state.isAsleep || closed {
            left = nil
            dismiss()
            return
        }
        model.settings?.state = state
        if model.shortcutIssue != state.searchShortcutIssue {
            model.shortcutIssue = state.searchShortcutIssue
        }
        model.update(state, search: search)
    }

    func suppressRepeat(_ code: UInt16) -> Bool {
        guard let model else { return false }
        if model.settings != nil { return code == 53 }
        if model.timeline != nil { return code == 46 || code == 49 || code == 53 }
        return model.detail != nil && (code == 49 || code == 53)
    }

    private var focusTakesArrows: Bool {
        guard let window, let focus = window.firstResponder, focus !== window,
            focus !== window.contentView
        else { return false }
        return (focus as? NSTextView)?.isFieldEditor != true
    }

    private func findSetting(
        _ code: UInt16,
        _ flags: NSEvent.ModifierFlags,
        in settings: SettingsModel
    ) -> Bool {
        if code == 3, flags == .command {
            settings.focusSearch()
            return true
        }
        guard settings.isSearching, flags.isEmpty, isTyping(window) else { return false }
        switch code {
        case 125: settings.moveMatch(1)
        case 126: settings.moveMatch(-1)
        case 36, 76: settings.openMatch()
        default: return false
        }
        return true
    }

    func handle(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> Bool {
        guard let model else { return false }
        if let settings = model.settings, settings.page != nil, !settings.cleaningUp,
            code == 53, flags.isEmpty, !settings.query.isEmpty
        {
            settings.query = ""
            return true
        }
        if let settings = model.settings, settings.page != nil, !settings.cleaningUp,
            code == 13 && flags == .command || code == 53 && flags.isEmpty
        {
            settings.closePage()
            return true
        }
        if code == 13, flags == .command {
            dismiss(restore: true)
            return true
        }
        if let settings = model.settings, !settings.cleaningUp,
            findSetting(code, flags, in: settings)
        {
            return true
        }
        if model.settings != nil {
            guard code == 53, flags.isEmpty else { return false }
            if model.settings?.cleaningUp == true {
                dismiss(restore: true)
            } else if let shortcut = model.settings?.quickSearchShortcut, shortcut.listening {
                shortcut.cancel()
            } else if let settings = model.settings, !settings.query.isEmpty {
                settings.query = ""
            } else {
                model.returnToSearch()
            }
            return true
        }
        if code == 43, flags == .command {
            openSettings()
            return true
        }
        if code == 15, flags == [.command, .option] {
            if let session = model.timeline, session.isRecent {
                model.closeTimeline()
            } else {
                enterRecent()
            }
            return true
        }
        if let timeline = model.timeline {
            if timeline.player.sound == .asking {
                guard flags.isEmpty else { return false }
                switch code {
                case 36, 48, 49, 76: return false
                case 46, 53: timeline.player.cancelSound()
                default: break
                }
                return true
            }
            if code == 36 || code == 49 || code == 76 {
                if timeline.player.backControlFocused {
                    guard flags.isEmpty else { return false }
                    model.closeTimeline()
                    return true
                }
                if timeline.player.soundControlFocused, timeline.player.hasSpeech {
                    guard flags.isEmpty else { return false }
                    timeline.player.toggleSound()
                    return true
                }
            }
            return model.timelineKey(code)
        }
        if code == 15, flags == .command {
            model.openTimeline()
            return true
        }
        let marks = model.marks
        guard flags.isEmpty else {
            guard model.detail == nil, !model.searching, !model.items.isEmpty else { return false }
            switch (code, flags) {
            case (125, .shift), (126, .shift):
                guard marks.phase == .idle else { return true }
                window?.leaveQuery()
                let end = marks.lead ?? model.selection
                model.move(end + (code == 125 ? 1 : -1) - model.selection)
                marks.extend(from: end, to: model.selection)
            case (36, .command), (76, .command):
                marks.toggle(at: model.selection)
            default: return false
            }
            return true
        }
        switch code {
        case 53:
            if model.detail != nil, let player = model.detailPlayer, player.sound == .asking {
                player.cancelSound()
            } else if model.detail != nil {
                model.back()
            } else if model.searching || !marks.escape() {
                dismiss(restore: true)
            }
        case 125, 126:
            guard model.detail == nil else {
                guard model.detailPlayer?.sound != .asking, !focusTakesArrows else { return false }
                model.step(code == 125 ? 1 : -1)
                return true
            }
            guard marks.phase == .idle else { return true }
            window?.leaveQuery()
            model.move(code == 125 ? 1 : -1)
            marks.cursorMoved()
        case 36, 76:
            guard model.detail == nil else {
                guard let player = model.detailPlayer, player.sound != .asking else { return false }
                return player.showNextMatch()
            }
            guard marks.phase == .idle else { return true }
            model.open()
        default: return false
        }
        return true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let current = notification.object as? NSWindow, current === window else { return }
        model?.timeline?.player.opening?.cancel()
        if !onPage { current.level = .floating }
        model?.settings?.focused()
        windowChanged()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let current = notification.object as? NSWindow, current === window else { return }
        defer { windowChanged() }
        model?.timeline?.player.opening?.cancel()
        model?.settings?.quickSearchShortcut?.cancel()
        guard !keepOpen.on, !onPage else { return }
        if model?.settings != nil, current.attachedSheet != nil || hasModalWindow() { return }
        let search = model?.kept
        dismiss()
        left = search.map { ($0, clock()) }
    }

    func closeAfterCleanup(checkingEvery interval: Duration = .milliseconds(500)) {
        guard let shown = model else { return }
        cleanupClose?.cancel()
        cleanupClose = Task { [weak self] in
            var wait = CleanupWait()
            var wasCovered = false
            while !Task.isCancelled, let self, self.model === shown {
                if shown.settings != nil {
                    wasCovered = true
                } else if wasCovered || wait.isOver(self.typing(self.window), at: self.clock()) {
                    let search = shown.kept
                    if let window = self.window, self.hasKeys(window) {
                        self.stopTyping(besides: window)
                    }
                    self.dismiss()
                    self.left = search.map { ($0, self.clock()) }
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private static func editor(in window: NSWindow?) -> NSTextView? {
        guard let editor = window?.firstResponder as? NSTextView, editor.isEditable else {
            return nil
        }
        return editor
    }

    private func stopTyping(besides closing: NSWindow) {
        for other in ownWindows() where other !== closing && Self.editor(in: other) != nil {
            other.makeFirstResponder(nil)
        }
    }

    func dismiss(restore: Bool = false) {
        let closing = model
        left = nil
        model = nil
        closing?.settings?.quickSearchShortcut?.cancel()
        closing?.settings?.closePage()
        closing?.closeTimeline()
        closing?.pictures?.clear()
        closing?.stopSearching()
        canAccess = nil
        defer { windowChanged() }
        keepOpen.on = false
        for (center, token) in watchers { center.removeObserver(token) }
        watchers = []
        guard let window else { return }
        self.window = nil
        retire(window)
        if restore, let previous, !previous.isTerminated {
            self.restore(previous)
        }
        previous = nil
    }
}

final class SearchWindow: NSPanel {
    weak var model: SearchPanelModel?
    var showsPage = false
    var timelineKeyWindow: (NSWindow) -> Bool = { $0.isKeyWindow }
    var keys: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
    var suppressRepeat: ((UInt16) -> Bool)?
    override var canBecomeKey: Bool { true }

    private var pressed: String?
    private var swallowing = false

    func leaveQuery() {
        guard let editor = firstResponder as? NSTextView, editor.isFieldEditor,
            editor.selectedRange().length > 0
        else { return }
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
    }

    private func copySelectedResult() {
        if let editor = firstResponder as? NSTextView, editor.selectedRange().length > 0 {
            editor.copy(nil)
        } else {
            model?.copyText()
        }
    }

    private func copyOpenedText() {
        guard let model, model.canCopyText() else { return }
        if let editor = firstResponder as? NSTextView {
            if editor.selectedRange().length > 0 {
                editor.copy(nil)
                return
            }
        } else {
            let before = model.clipboard().changeCount
            _ = firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            if model.clipboard().changeCount != before { return }
        }
        model.copyText()
    }

    func continuePress(from old: SearchWindow) {
        pressed = old.pressed
        swallowing = old.swallowing
    }

    func isLatePress(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            let place = model?.place
            if event.clickCount > 1, let pressed, pressed != place {
                swallowing = true
                return true
            }
            swallowing = false
            pressed = place
            return false
        case .leftMouseDragged: return swallowing
        case .leftMouseUp:
            defer { swallowing = false }
            return swallowing
        default: return false
        }
    }

    private func captureShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, isKeyWindow, let model = model?.settings,
            model.section == .shortcuts,
            let shortcut = model.quickSearchShortcut, shortcut.listening
        else { return false }
        if event.modifierFlags.intersection([.control, .command, .option, .shift]) == .command,
            let key = event.charactersIgnoringModifiers?.lowercased(), key == "c" || key == "w"
        {
            return false
        }
        return shortcut.record(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            repeated: event.isARepeat
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if event.type == .keyDown, !flags.isEmpty || (event.keyCode != 123 && event.keyCode != 124)
        {
            model?.timeline?.player.opening?.cancel()
        }
        if captureShortcut(event) { return true }
        if event.type == .keyDown, flags == .command, model?.settings != nil,
            event.charactersIgnoringModifiers?.lowercased() == "c",
            let editor = Self.selection(in: firstResponder)
        {
            editor.copy(nil)
            return true
        }
        if event.type == .keyDown, flags == .command,
            event.charactersIgnoringModifiers?.lowercased() == "c",
            model?.settings?.page == .remoteMCP, let remote = model?.settings?.remote,
            let server = remote.server
        {
            if !event.isARepeat { remote.copyURL(server) }
            return true
        }
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            if let model, model.settings == nil, model.timeline == nil,
                key == "c" || event.characters?.lowercased() == "c"
            {
                if model.showsDetail { copyOpenedText() } else { copySelectedResult() }
                return true
            }
            if key == "r", model?.settings == nil { return keys?(15, .command) ?? false }
            if key == "w" { return event.isARepeat || keys?(13, .command) ?? false }
            if key == "," { return keys?(43, .command) ?? false }
            if key == "f", model?.settings != nil { return keys?(3, .command) ?? false }
            if key == "c", model?.settings != nil {
                return firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) ?? false
            }
            if let editor = firstResponder as? NSTextView {
                switch key {
                case "a": editor.selectAll(nil)
                case "c": editor.copy(nil)
                case "v": editor.paste(nil)
                case "x": editor.cut(nil)
                case "z": editor.undoManager?.undo()
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z",
            let editor = firstResponder as? NSTextView
        {
            editor.undoManager?.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func selection(in responder: NSResponder?) -> NSTextView? {
        guard let editor = responder as? NSTextView, editor.isFieldEditor,
            editor.selectedRange().length > 0
        else { return nil }
        return editor
    }

    static func blocksRepeat(_ code: UInt16, additional: ((UInt16) -> Bool)?) -> Bool {
        code == 36 || code == 76 || additional?(code) == true
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let previous = firstResponder
        let changed = super.makeFirstResponder(responder)
        if changed, previous !== firstResponder { model?.timeline?.player.opening?.cancel() }
        if changed, model?.returned == true { leaveQuery() }
        return changed
    }

    override func sendEvent(_ event: NSEvent) {
        if captureShortcut(event) || isLatePress(event) { return }
        switch event.type {
        case .keyDown:
            let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
            let composing = (firstResponder as? NSTextView)?.hasMarkedText() == true
            if let opening = model?.visibleTimeline?.player.opening {
                if !composing, flags.isEmpty, event.keyCode == 123 || event.keyCode == 124 {
                    opening.step(event, in: self)
                    return
                }
                opening.cancel()
            }
            if composing { break }
            if event.isARepeat, flags.isEmpty,
                Self.blocksRepeat(event.keyCode, additional: suppressRepeat)
            {
                return
            }
            if keys?(event.keyCode, flags) == true { return }
        case .keyUp where event.keyCode == 124:
            model?.visibleTimeline?.player.opening?.release(at: event.timestamp)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify,
            .swipe, .flagsChanged:
            model?.visibleTimeline?.player.opening?.cancel()
        default: break
        }
        super.sendEvent(event)
    }
}
