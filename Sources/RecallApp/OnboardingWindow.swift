import AppKit
import RecallCore
import RecallKit
import SwiftUI

@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    private static var current: OnboardingWindow?

    static func shared(for dataDirectory: URL) -> OnboardingWindow {
        if let current { return current }
        let created = OnboardingWindow(dataDirectory: dataDirectory)
        current = created
        return created
    }

    private let dataDirectory: URL
    private(set) var window: NSWindow?
    private var model: OnboardingModel?
    var firstPauseSaved = true
    var onAction: (MenuAction) -> Void = { _ in }
    var searchShortcut: () -> HotKeyCombo? = { nil }
    var latestSeen: @MainActor () async -> String? = { nil }
    var menuBarItemShown: () -> Bool? = { nil }
    var isSetupUnfinished: () -> Bool = { false }
    var present: @MainActor (NSWindow) -> Void = { AskedWindow.show($0) }
    var frontApp: @MainActor () -> String? = {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
    var putOnTop: @MainActor (NSWindow) -> Void = { $0.orderFrontRegardless() }
    var isOpen: @MainActor (NSWindow) -> Bool = { $0.isVisible }
    var keyWindow: @MainActor () -> NSWindow? = { NSApp.keyWindow }
    var hasQuestion: @MainActor () -> Bool = {
        !PermissionGuideDesktop.current(own: PermissionGuideDesktop.nobody).questions.isEmpty
    }
    var hasStartQuestion: @MainActor () -> Bool = { PermissionGuideDesktop.hasStartQuestion() }
    var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    private(set) var returning: Task<Void, Never>?
    var restore: (() -> Void)?
    var onClosed: () -> Void = {}

    init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    @discardableResult
    func showIfNeeded(controller: AppController, previous: AppStatus?) -> Bool {
        let record = OnboardingRecord.load(from: dataDirectory)
        let report = Permissions.current()
        let returns = PermissionReturn.current(previous: previous, record: record, report: report)
        let moved = PermissionReturn.hasMoved(record: record, report: report)
        try? OnboardingRecord.afterLaunch(
            record,
            moved: moved,
            isRelease: SignedUpdateIdentity.isRelease
        )?.save(in: dataDirectory)
        guard returns || moved || OnboardingRecord.shouldShow(record: record, report: report) else {
            return false
        }
        firstPauseSaved = NewInstall.prepare(controller, record: record)
        let opened = PermissionReturn.isOpenedByPerson(
            previous: previous,
            build: controller.state.buildStamp,
            isLoginLaunch: PermissionReturn.isLoginLaunch(
                NSAppleEventManager.shared().currentAppleEvent
            ),
            isUpdateLaunch: ProcessInfo.processInfo.environment[UpdateLaunchID.environmentKey]
                != nil
        )
        show(returning: returns, moved: moved, inFront: returns || moved || opened)
        return true
    }

    func historyIsBack() {
        restore = nil
        model?.offersRestore = false
    }

    func bringForwardIfVisible() -> Bool {
        guard let window, window.isVisible else { return false }
        bringForwardAsAsked(window)
        return true
    }

    private func bringForwardAsAsked(_ window: NSWindow) {
        present(window)
        window.orderFrontRegardless()
    }

    private static func bringForward(_ window: NSWindow, inFront: Bool = true) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if inFront { window.orderFrontRegardless() }
    }

    func showSetup() {
        closeLastPage()
        show(asked: true)
    }

    func closeLastPage() {
        if let model, model.keepsRecording || model.hasMoved { finish(startRecording: false) }
        guard model == nil, let window else { return }
        self.window = nil
        window.close()
    }

    func show(
        returning: Bool = false,
        moved: Bool = false,
        inFront: Bool = true,
        asked: Bool = false
    ) {
        if let window {
            guard asked else { return Self.bringForward(window) }
            model?.wasAskedFor = true
            return bringForwardAsAsked(window)
        }
        let model = makeModel(returning: returning, moved: moved, asked: asked)
        let window = makeWindow(model: model)
        if returning { window.title = "Recall" }
        Self.center(window)
        model.startPolling()
        if asked { return bringForwardAsAsked(window) }
        Self.bringForward(window, inFront: inFront)
    }

    func makeModel(
        returning: Bool,
        moved: Bool,
        asked: Bool = false,
        loginItem: LoginItem = .system,
        check: @escaping () -> PermissionReport = { Permissions.currentWithChosenApps() }
    ) -> OnboardingModel {
        let control = RecordingControl(dataDirectory: dataDirectory)
        let record = OnboardingRecord.load(from: dataDirectory)
        let model = OnboardingModel(
            loginItem: loginItem,
            check: check,
            menuBarItemShown: menuBarItemShown,
            isPaused: { control.currentOrPaused().paused },
            isUnfinished: isSetupUnfinished
        )
        model.isReturning = returning
        model.wasAskedFor = asked
        model.wasSetUp = record != nil
        model.hasMoved = moved
        if moved { model.wasSkipped = record?.skipped ?? [] }
        return model
    }

    func makeWindow(model: OnboardingModel) -> NSWindow {
        fit(model, to: NSScreen.main)
        let setup = ClaudeSetup.forThisApp(dataDirectory: dataDirectory)
        let view = OnboardingView(
            model: model,
            claudeCommand: setup?.command,
            onRestore: restore,
            runConnect: { reviewed in
                await Task.detached {
                    setup?.connectFromApp(replacing: reviewed) ?? .failed(127)
                }.value
            },
            onSkip: { [weak self] in self?.finish(startRecording: false) },
            onFinish: { [weak self] in self?.finish(startRecording: true) }
        )
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = model.hasMoved ? "Recall" : "Welcome to Recall"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        self.model = model
        model.answered = { [weak self] in self?.comeBack() }
        model.leaves = { [weak self] in self?.returning?.cancel() }
        return window
    }

    @discardableResult
    func comeBack() -> Task<Void, Never> {
        returning?.cancel()
        let task = Task { [weak self, pause] in
            var waits = 40
            while !Task.isCancelled, self?.isAsked() == true {
                guard waits > 0 else { return }
                waits -= 1
                await pause(.milliseconds(250))
            }
            await self?.goOnTop(coversSettings: true, isAsked: { $0.isAsked() }) {
                $0.model == nil ? nil : $0.window
            }
        }
        returning = task
        return task
    }

    @discardableResult
    func comeBackAfterStart() -> Task<Void, Never> {
        returning?.cancel()
        let page = window
        let task = Task { [weak self, pause] in
            var looks = 120
            while looks > 0, !Task.isCancelled, self?.lastPage(page) != nil {
                guard self?.hasStartQuestion() == true else {
                    looks -= 1
                    await pause(.milliseconds(250))
                    continue
                }
                var waits = 2400
                while !Task.isCancelled, self?.lastPage(page) != nil,
                    self?.hasStartQuestion() == true
                {
                    guard waits > 0 else { return }
                    waits -= 1
                    await pause(.milliseconds(250))
                }
                await self?.goOnTop(coversSettings: false, isAsked: { $0.hasStartQuestion() }) {
                    $0.lastPage(page)
                }
            }
        }
        returning = task
        return task
    }

    private func lastPage(_ page: NSWindow?) -> NSWindow? {
        guard model == nil, let page, page === window, isOpen(page) else { return nil }
        return page
    }

    private func isAsked() -> Bool { hasQuestion() || hasStartQuestion() }

    private func goOnTop(
        coversSettings: Bool,
        isAsked: @MainActor (OnboardingWindow) -> Bool,
        page: @MainActor (OnboardingWindow) -> NSWindow?
    ) async {
        var staysBehindSettings = !coversSettings
        for time in [Duration.zero, .milliseconds(300), .milliseconds(700)] {
            if time > .zero { await pause(time) }
            guard !Task.isCancelled, let window = page(self), isOpen(window) else { return }
            guard !isAsked(self) else { return }
            let front = frontApp()
            if staysBehindSettings, front == PermissionGuideDesktop.settingsBundle { return }
            let key = keyWindow()
            guard Self.mayComeBack(over: front),
                key == nil || key === window || key is PermissionGuidePanel
            else { continue }
            putOnTop(window)
            staysBehindSettings = true
        }
    }

    static func mayComeBack(
        over front: String?,
        own: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        guard let front, front != own else { return true }
        return [
            PermissionGuideDesktop.settingsBundle, "com.apple.finder",
            "com.apple.UserNotificationCenter", "com.apple.SecurityAgent",
        ].contains(front)
    }

    private func fit(_ model: OnboardingModel?, to screen: NSScreen?) {
        guard let model, let visible = screen?.visibleFrame else { return }
        let height = Self.contentHeight(in: visible)
        if model.maxHeight != height { model.maxHeight = height }
    }

    static func contentHeight(in visible: NSRect) -> CGFloat {
        NSWindow.contentRect(forFrameRect: visible, styleMask: [.titled, .closable]).height
    }

    func windowDidChangeScreen(_ notification: Notification) {
        fit(model, to: window?.screen)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, let visible = window.screen?.visibleFrame else { return }
        let origin = Self.origin(for: window.frame, in: visible)
        if origin != window.frame.origin { window.setFrameOrigin(origin) }
    }

    static func origin(for frame: NSRect, in visible: NSRect) -> NSPoint {
        let lowest = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        let leftmost = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        return NSPoint(x: leftmost, y: lowest)
    }

    static func center(_ window: NSWindow) {
        if let size = window.contentViewController?.view.fittingSize, size.width > 0,
            size.height > 0
        {
            window.setContentSize(size)
        }
        window.center()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model != nil else {
            window = nil
            return true
        }
        finish(startRecording: false)
        return false
    }

    private func announceProblem() {
        guard let error = model?.startError else { return }
        AccessibilityNotification.Announcement(error).post()
    }

    func startAfterResuming() {
        finish(startRecording: true, onlyIfResumed: true)
        if let window, model?.startError != nil { Self.bringForward(window) }
    }

    private func finish(startRecording: Bool, onlyIfResumed: Bool = false) {
        guard let model, let window else { return }
        if startRecording {
            model.refresh()
            guard !model.hasJustChanged, !model.keepsRecording else { return }
            guard model.startRecording(in: dataDirectory, onlyIfResumed: onlyIfResumed) else {
                return announceProblem()
            }
        } else {
            guard model.skip(firstPauseSaved: firstPauseSaved, in: dataDirectory) else {
                return announceProblem()
            }
        }
        firstPauseSaved = true
        model.stopPolling()
        returning?.cancel()
        model.answered = {}
        model.leaves = {}
        self.model = nil
        onClosed()
        guard startRecording else {
            self.window = nil
            window.close()
            return
        }
        let done = OnboardingDoneView(
            shortcut: { [searchShortcut] in searchShortcut()?.symbols },
            latestSeen: latestSeen,
            access: { OnboardingAccess(report: Permissions.currentWithChosenApps()) },
            onAction: { [weak self, weak window] action in
                window?.performClose(nil)
                DispatchQueue.main.async { [weak self] in self?.onAction(action) }
            },
            onDone: { [weak window] in window?.performClose(nil) }
        )
        window.contentViewController = NSHostingController(rootView: done)
        Self.center(window)
        comeBackAfterStart()
    }
}
