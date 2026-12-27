import AppKit
import ApplicationServices
import SwiftUI

@MainActor
protocol ContextRangeInput: AnyObject {
    func start(_ deliver: @escaping @MainActor (ContextRangeGesture.Input) -> Void) -> Bool
    func stop()
    func keyboardIsClear() -> Bool
}

@MainActor
@Observable
final class ContextRangeController {
    private(set) var state = ContextRangeState()
    private var readiness = ContextRangeAvailability.sessionUnavailable
    private(set) var result: String?
    private(set) var waiting: Date?
    private(set) var notice: String?
    static let longestResume: TimeInterval = 12 * 3_600
    var onChange: (ContextRangeMenu) -> Void = { _ in }
    var onCopied: () -> Void = {}
    var requestFrames: ((ClosedRange<Date>, @escaping @MainActor () -> Bool) -> Void)?
    private let input: any ContextRangeInput
    private let saveMode: (String) -> Void
    private let saveMark: (Date?) -> Void
    private let saveOn: (Bool) -> Void
    @ObservationIgnored private var staysOn: Bool
    private let wasDeleted: (Date) -> Bool
    @ObservationIgnored private var savedMark: Date?
    @ObservationIgnored private var closed = false
    private let availability: () -> ContextRangeAvailability
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private var listeningSince: TimeInterval?
    @ObservationIgnored private var heldKeys = 0
    private var epoch = UUID()
    private var saveEpoch = UUID()
    private let copy: (String) -> Bool

    init(
        input: any ContextRangeInput,
        savedMode: String? = nil,
        saveMode: @escaping (String) -> Void = { _ in },
        savedOn: Bool = false,
        saveOn: @escaping (Bool) -> Void = { _ in },
        savedMark: Date? = nil,
        saveMark: @escaping (Date?) -> Void = { _ in },
        wasDeleted: @escaping (Date) -> Bool = { _ in false },
        availability: @escaping () -> ContextRangeAvailability,
        now: @escaping () -> Date = Date.init,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        copy: @escaping (String) -> Bool
    ) {
        self.input = input
        self.saveMode = saveMode
        self.saveMark = saveMark
        self.saveOn = saveOn
        staysOn = savedOn
        self.wasDeleted = wasDeleted
        self.savedMark = savedMark
        self.availability = availability
        self.now = now
        self.uptime = uptime
        self.copy = copy
        if let savedMode, let mode = ContextRangeGesture.Mode(rawValue: savedMode) {
            state.mode = mode
        }
        state.setEnabled(savedOn)
        guard let savedMark else { return }
        if let problem = problem(with: savedMark) {
            drop(because: problem)
        } else {
            waiting = savedMark
            state.setEnabled(true)
        }
    }

    private func keepOn(_ on: Bool) {
        guard on != staysOn else { return }
        staysOn = on
        saveOn(on)
    }

    private static let deleted = "recordings were deleted after it began"

    private func problem(with start: Date) -> String? {
        let age = now().timeIntervalSince(start)
        let time = start.formatted(date: .abbreviated, time: .shortened)
        if age < 0 { return "its start time, \(time), is in the future" }
        if age > Self.longestResume { return "it began more than 12 hours ago, at \(time)" }
        if wasDeleted(start) { return Self.deleted }
        return nil
    }

    private func drop(because problem: String) {
        waiting = nil
        savedMark = nil
        state.setEnabled(staysOn)
        notice = "The open mark ended, because \(problem)."
        saveMark(nil)
    }

    private func record(evenIfClosed: Bool = false) {
        let start = state.markedSince ?? waiting
        guard start != savedMark, !closed || evenIfClosed else { return }
        savedMark = start
        saveMark(start)
    }

    var enabled: Bool { state.phase != .disabled }
    var active: Bool {
        if case .marking = state.phase { return true }
        return false
    }

    var available: Bool { enabled && readiness == .ready }
    var canRetry: Bool { available && !active && listeningSince == nil }
    var retryTitle: String {
        state.mode == .singleTap ? "Retry Single-Tap Fn" : "Retry Double-Tap Fn"
    }

    var guidance: String {
        guard enabled else { return "Time marker is off." }
        switch readiness {
        case .starting:
            return "Recall is starting. Wait for recording to begin."
        case .paused:
            return "Recording is paused. Choose Resume Recording in the Recall menu."
        case .needsAccessibility:
            return
                "Time marking needs Accessibility. Open Settings → Permissions. Audio can still be recording."
        case .recordingUnavailable:
            return "Time marking is unavailable. Check the Recall menu for details."
        case .sessionUnavailable:
            return "Recall can’t verify this session. "
                + "Try again when your Mac is awake and unlocked."
        case .needsCalibration:
            return "Recording is on. Recall needs to confirm this Mac is unlocked. "
                + "Leave Recall open. It checks again after your next normal lock and unlock."
        case .ready:
            let action = state.mode == .singleTap ? "Tap Fn once" : "Double-tap Fn"
            if active {
                return listeningSince == nil
                    ? "Marking now. Choose Stop and Copy to finish."
                    : "Marking now. \(action) or choose Stop and Copy to finish."
            }
            if canRetry {
                return "Recall couldn’t monitor Fn. No permission was requested. "
                    + "Choose Start Marking to mark manually."
            }
            return
                "\(action) to start. Look for Marking in the menu bar. If nothing happens, choose Start Marking."
        }
    }

    var menu: ContextRangeMenu {
        guard available else { return .off }
        return active ? .marking : .ready
    }

    func setEnabled(_ enabled: Bool) {
        closed = false
        waiting = nil
        notice = nil
        suspend()
        state.setEnabled(enabled)
        keepOn(enabled)
        refreshAvailability()
    }

    func refreshAvailability() {
        guard enabled else { return }
        if let waiting, let problem = problem(with: waiting) {
            drop(because: problem)
            guard enabled else { return }
        }
        let next = availability()
        guard next == .ready else {
            if available { suspend() }
            if readiness != next { readiness = next }
            return
        }
        guard !available else { return }
        readiness = .ready
        if let start = waiting {
            waiting = nil
            state.resume(from: start)
            keepOn(true)
            saveMark(start)
        }
        startListening()
        onChange(menu)
    }

    func setMode(_ mode: ContextRangeGesture.Mode) {
        guard !active, state.mode != mode else { return }
        state.mode = mode
        saveMode(mode.rawValue)
        if listeningSince != nil {
            stopListening()
            retryMonitoring()
        }
    }

    func retryMonitoring() {
        guard canRetry else { return }
        refreshAvailability()
        guard canRetry else { return }
        result = nil
        startListening()
    }

    private func startListening() {
        let token = UUID()
        epoch = token
        let start = uptime()
        let installed = input.start { [weak self] event in
            guard let self, epoch == token else { return }
            receive(event)
        }
        guard epoch == token else { return }
        if installed {
            listeningSince = start
        } else {
            epoch = UUID()
            input.stop()
        }
    }

    private func stopListening() {
        epoch = UUID()
        if listeningSince != nil { input.stop() }
        listeningSince = nil
    }

    func suspend() {
        stopListening()
        heldKeys = 0
        readiness = .sessionUnavailable
        saveEpoch = UUID()
        endMark()
    }

    func receive(_ event: ContextRangeGesture.Input) {
        guard available, let listeningSince else { return }
        let timestamp: TimeInterval
        let pressed: Bool
        switch event {
        case .otherKeyDown, .otherKeyUp, .interrupted:
            if case .otherKeyDown(let repeating) = event {
                heldKeys = repeating ? max(heldKeys, 1) : heldKeys + 1
            } else if case .otherKeyUp = event {
                heldKeys = max(0, heldKeys - 1)
            }
            if state.pending { _ = state.receive(event, at: now(), available: available) }
            return
        case .modifiedFn:
            _ = state.receive(event, at: now(), available: available)
            return
        case .fnDown(let time):
            timestamp = time
            pressed = true
        case .fnUp(let time):
            timestamp = time
            pressed = false
        }
        let delay = uptime() - timestamp
        guard timestamp >= listeningSince, delay.isFinite, delay >= -0.1 else { return }
        let boundary = now().addingTimeInterval(-max(0, delay))
        refreshAvailability()
        guard available else { return }
        if heldKeys > 0 {
            _ = state.receive(.modifiedFn(pressed: pressed), at: boundary, available: true)
            if !pressed, input.keyboardIsClear() {
                heldKeys = 0
                rejectEarlierTaps()
            }
            return
        }
        finish(state.receive(event, at: boundary, available: true))
    }

    func toggle() {
        let boundary = now()
        rejectEarlierTaps()
        let resumes = waiting != nil
        refreshAvailability()
        if resumes, waiting == nil { return }
        finish(state.toggle(at: boundary, available: available))
    }

    private func rejectEarlierTaps() {
        if let listeningSince { self.listeningSince = max(listeningSince, uptime()) }
    }

    func cancel() {
        saveEpoch = UUID()
        if waiting != nil { drop(because: Self.deleted) }
        endMark()
        record(evenIfClosed: true)
    }

    func cancelMarking() {
        if waiting != nil { keepOn(true) }
        waiting = nil
        endMark()
    }

    private func endMark() {
        rejectEarlierTaps()
        state.cancel()
        result = nil
        record()
        onChange(menu)
    }

    func shutdown() {
        closed = true
        waiting = nil
        suspend()
        state.setEnabled(false)
    }

    private func finish(_ range: ContextRangeState.MarkedRange?) {
        let token = saveEpoch
        record()
        onChange(menu)
        if active {
            result = nil
            notice = nil
        }
        guard let range, saveEpoch == token else { return }
        let copied = copy(range.command)
        guard saveEpoch == token else { return }
        if copied {
            result =
                "Copied the $recall-context command. Paste with Command-V, then review and send it in chat."
            onCopied()
            requestFrames?(range.bounds) { [weak self] in
                guard let self, saveEpoch == token, available else { return false }
                return availability() == .ready
            }
        } else {
            result = "Could not copy. Mark the interval again to retry."
        }
    }
}

@MainActor
final class ContextRangeMacInput: ContextRangeInput {
    private var local: Any?
    private var global: Any?

    func start(_ deliver: @escaping @MainActor (ContextRangeGesture.Input) -> Void) -> Bool {
        stop()
        guard AXIsProcessTrusted() else { return false }
        let mask: NSEvent.EventTypeMask = [
            .flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { deliver(Self.input(event)) }
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { deliver(Self.input(event)) }
        }
        return local != nil && global != nil
    }

    func stop() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
    }

    func keyboardIsClear() -> Bool {
        for key: CGKeyCode in 0..<128 where key != 57 && key != 63 {
            if CGEventSource.keyState(.combinedSessionState, key: key) { return false }
        }
        return true
    }

    static func input(_ event: NSEvent) -> ContextRangeGesture.Input {
        if event.type == .keyDown { return .otherKeyDown(repeating: event.isARepeat) }
        if event.type == .keyUp { return .otherKeyUp }
        let forbidden: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
        guard event.type == .flagsChanged, event.keyCode == 63 else { return .interrupted }
        let pressed = event.modifierFlags.contains(.function)
        guard event.modifierFlags.intersection(forbidden).isEmpty else {
            return .modifiedFn(pressed: pressed)
        }
        return pressed ? .fnDown(event.timestamp) : .fnUp(event.timestamp)
    }
}

struct ContextRangeSettings: View {
    @Bindable var controller: ContextRangeController
    var mark: SettingsMark?

    var body: some View {
        Section("Context time marker") {
            Toggle(
                "Enable time marker",
                isOn: Binding(
                    get: { controller.enabled },
                    set: { controller.setEnabled($0) }
                )
            )
            .marked(.timeMarker, mark)
            Picker(
                "Fn gesture",
                selection: Binding(
                    get: { controller.state.mode },
                    set: { controller.setMode($0) }
                )
            ) {
                Text("Single Tap").tag(ContextRangeGesture.Mode.singleTap)
                Text("Double Tap").tag(ContextRangeGesture.Mode.doubleTap)
            }
            .modifier(ThemeControl())
            .pickerStyle(.segmented)
            .disabled(controller.active)
            Text(
                "Mark part of a recording. Stopping copies only a $recall-context command with both times. Nothing is sent. The marker stays on until you turn it off, unless Recall uses another data folder. Recall also remembers your gesture choice, and when an unfinished mark began, so it can go on after Recall restarts."
            )
            .foregroundStyle(.quiet)
            .fixedSize(horizontal: false, vertical: true)
            if let notice = controller.notice {
                Text(notice)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.enabled {
                Text(controller.result ?? controller.guidance)
                    .fixedSize(horizontal: false, vertical: true)
                if let start = controller.waiting {
                    Text(
                        "Marking since \(start.formatted(date: .abbreviated, time: .shortened)) goes on when marking is available."
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(controller.active ? "Stop and Copy" : "Start Marking") {
                        controller.toggle()
                    }
                    .disabled(!controller.available)
                    if controller.active || controller.waiting != nil {
                        Button("Cancel", role: .cancel) { controller.cancelMarking() }
                    } else if controller.canRetry {
                        Button(controller.retryTitle) { controller.retryMonitoring() }
                    }
                }
                Text(
                    "If Fn/Globe triggers a macOS shortcut, use the buttons above. Recall leaves system shortcuts unchanged."
                )
                .font(.caption)
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
                Text(
                    "With screen image sharing and a video trial on, copying may save overlapping video segments early, including frames outside the marked time. Pausing later keeps saved video."
                )
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { controller.refreshAvailability() }
    }
}
