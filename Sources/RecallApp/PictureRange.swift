import AppKit
import LocalAuthentication
import RecallKit
import RecallServer

struct PictureRangeApp: Equatable, Sendable {
    let kind: VisualClientKind
    let launcher: VisualCodeIdentity
    let signature: String

    init?(kind: VisualClientKind, launcher: VisualCodeIdentity) {
        let grant = VisualImageGrant(team: launcher.team, identifier: launcher.identifier)
        guard let signature = VisualAccessModel.label(grant) else { return nil }
        self.kind = kind
        self.launcher = launcher
        self.signature = signature
    }
}

struct PictureRangeState: Equatable {
    struct Open: Equatable {
        var app: String
        var pictures: Int
        var since: Date
        var until: Date
        var closesAt: Date
    }

    var isOn = false
    var isAsking = false
    var isSetUp = false
    var apps: [PictureRangeApp] = []
    var open: Open?
    var sent: [VisualSentPicture] = []
    var note: String?
}

struct PictureRangeSource {
    let id: UUID
    let startedAt: Date
    let registration: @MainActor (VisualClientKind) -> UUID?
    let launchers: @MainActor (UUID) -> [VisualCodeIdentity]
    let choose:
        @Sendable (_ since: Date, _ until: Date, _ display: UInt32?) async -> VisualShareChoice?
    let savedEveryWindow: @Sendable (_ since: Date, _ until: Date) async -> Bool
    let open: @MainActor (VisualShare) -> Bool
    let close: @MainActor () -> Void
    let status: @MainActor () -> VisualShareStatus?
    let sent: @MainActor () -> [VisualSentPicture]
}

@MainActor
final class PictureRange {
    typealias Confirm = @MainActor (_ reason: String) async -> Bool
    typealias Prepare = @MainActor (_ range: ClosedRange<Date>) async -> Void

    static let length: TimeInterval = 600
    static let longestAnswer: TimeInterval = 120
    static let longestSave: Duration = .seconds(20)
    static let longestWait: Duration = .seconds(10)
    static let lateFrames: Duration = .seconds(6)
    static let nothing =
        "No pictures to share from the last 10 minutes. Recall keeps back what it can’t check. "
        + "Close Recall’s windows while you record, and share before you pause."
    static let stopped = "Nothing was shared."
    static func everyWindow(from since: Date, to until: Date) -> String {
        "No pictures to share from \(time(since)) to \(time(until)). "
            + "“\(RecordChoiceWords.everyWindow)” was on, and AI apps get no pictures from that."
    }

    private let source: () -> PictureRangeSource?
    private let switchedOnAt: () -> Date?
    private let prepare: Prepare
    private let confirm: Confirm
    private let displayName: @MainActor (UInt32) -> String?
    private let display: () -> UInt32?
    private let endQuestion: () -> Void
    private let now: () -> Date
    private var asking: UUID?
    private var note: (source: UUID, text: String, at: Date)?

    init(
        source: @escaping () -> PictureRangeSource?,
        switchedOnAt: @escaping () -> Date?,
        prepare: @escaping Prepare = { _ in },
        confirm: @escaping Confirm = PictureRange.askMacOS,
        displayName: @escaping @MainActor (UInt32) -> String? = PictureRange.name(ofDisplay:),
        display: @escaping () -> UInt32? = { PictureRange.displayInUse() },
        endQuestion: @escaping () -> Void = { PictureRange.question?.invalidate() },
        now: @escaping () -> Date = { Date() }
    ) {
        self.source = source
        self.switchedOnAt = switchedOnAt
        self.prepare = prepare
        self.confirm = confirm
        self.displayName = displayName
        self.display = display
        self.endQuestion = endQuestion
        self.now = now
    }

    var state: PictureRangeState {
        guard let source = source() else { return PictureRangeState() }
        let status = source.status()
        return PictureRangeState(
            isOn: true,
            isAsking: asking != nil,
            isSetUp: VisualClientKind.allCases.contains { source.registration($0) != nil },
            apps: VisualClientKind.allCases.flatMap { apps(of: $0, in: source) },
            open: status.map { status in
                let owner = VisualClientKind.allCases.first {
                    source.registration($0) == status.share.registration
                }
                return PictureRangeState.Open(
                    app: owner?.displayName ?? "an AI app",
                    pictures: status.share.choice.pictures.count,
                    since: status.share.choice.since,
                    until: status.share.choice.until,
                    closesAt: status.closesAt
                )
            },
            sent: source.sent(),
            note: note.flatMap { note in
                let age = now().timeIntervalSince(note.at)
                return note.source == source.id && (0..<Self.length).contains(age)
                    ? note.text : nil
            }
        )
    }

    private func apps(of kind: VisualClientKind, in source: PictureRangeSource) -> [PictureRangeApp]
    {
        guard let registration = source.registration(kind) else { return [] }
        return source.launchers(registration).compactMap {
            PictureRangeApp(kind: kind, launcher: $0)
        }
    }

    func stop() {
        if asking != nil { endQuestion() }
        asking = nil
        source()?.close()
    }

    func share(with app: PictureRangeApp) async {
        guard asking == nil, let source = source(),
            let registration = source.registration(app.kind)
        else { return }
        let ask = UUID()
        asking = ask
        note = nil
        defer { if asking == ask { asking = nil } }
        let display = display()
        let until = now()
        let since = max(
            until.addingTimeInterval(-Self.length),
            switchedOnAt() ?? source.startedAt
        )
        if since < until { await prepare(since...until) }
        guard asking == ask, self.source()?.id == source.id else { return }
        let choice = since < until ? await source.choose(since, until, display) : nil
        guard asking == ask, self.source()?.id == source.id else { return }
        guard let choice, !choice.pictures.isEmpty else {
            let hasEveryWindow =
                since < until ? await source.savedEveryWindow(since, until) : false
            guard asking == ask, self.source()?.id == source.id else { return }
            let reason = hasEveryWindow ? Self.everyWindow(from: since, to: until) : Self.nothing
            note = (source.id, reason, now())
            return
        }
        let askedAt = now()
        let confirmed = await confirm(
            Self.reason(choice, app: app, display: displayName(choice.displayID))
        )
        let waited = now().timeIntervalSince(askedAt)
        guard asking == ask, self.source()?.id == source.id else { return }
        guard confirmed, (0...Self.longestAnswer).contains(waited),
            source.registration(app.kind) == registration,
            source.open(
                VisualShare(registration: registration, launcher: app.launcher, choice: choice)
            )
        else {
            note = (source.id, Self.stopped, now())
            return
        }
    }

    static func reason(
        _ choice: VisualShareChoice,
        app: PictureRangeApp,
        display: String?
    ) -> String {
        let count = choice.pictures.count
        let pictures = count == 1 ? "1 picture" : "\(count) pictures"
        let screen = display.map { "your whole screen (\($0))" } ?? "one whole screen"
        return "share \(pictures) of \(screen) from \(time(choice.since)) to \(time(choice.until)) "
            + "with every \(app.kind.displayName) session from \(app.signature) "
            + "and the company behind it"
    }

    nonisolated static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func wordsArrive(
        within limit: Duration,
        newest: @escaping @Sendable () -> Date?
    ) async {
        let before = await Task.detached { newest() }.value
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
            let latest = await Task.detached { newest() }.value
            if let latest, latest > before ?? .distantPast { return }
        }
    }

    static func finished(_ work: [Task<Void, Never>], within limit: Duration) async {
        var left = work.count
        for task in work {
            Task {
                await task.value
                left -= 1
            }
        }
        let end = ContinuousClock.now + limit
        while left > 0, ContinuousClock.now < end {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
    }

    static func number(of screen: NSScreen) -> UInt32? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value
    }

    static func name(ofDisplay id: UInt32) -> String? {
        NSScreen.screens.first { number(of: $0) == id }?.localizedName
    }

    static func displayInUse() -> UInt32? {
        let place = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(place, $0.frame, false) }.flatMap(number)
    }

    private static var question: LAContext?

    static func askMacOS(_ reason: String) async -> Bool {
        let context = LAContext()
        question = context
        context.touchIDAuthenticationAllowableReuseDuration = 0
        let limit = Task {
            try? await Task.sleep(for: .seconds(longestAnswer))
            guard !Task.isCancelled else { return }
            context.invalidate()
        }
        defer {
            limit.cancel()
            if question === context { question = nil }
        }
        return
            (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason))
            ?? false
    }
}

extension MenuModel {
    static let shareTitle = "Share Pictures of the Last 10 Minutes"
    static let startAppFirst =
        "To share pictures, start a session in Codex, Claude Code or T3 Code first"

    static func pictureEntries(for range: PictureRangeState) -> [MenuEntry] {
        guard range.isOn else { return [] }
        var entries: [MenuEntry] = []
        if let open = range.open {
            entries.append(
                .info(
                    "\(open.app) can get \(open.pictures) picture\(open.pictures == 1 ? "" : "s"), "
                        + "\(PictureRange.time(open.since)) to \(PictureRange.time(open.until)), "
                        + "until \(PictureRange.time(open.closesAt))"
                )
            )
            entries.append(
                .button(MenuButton(title: "Stop Sharing Pictures", action: .stopSharingPictures))
            )
        } else if range.isAsking {
            entries.append(.info("Choosing pictures to share…"))
            entries.append(
                .button(MenuButton(title: "Don’t Share Pictures", action: .stopSharingPictures))
            )
        } else if !range.isSetUp {
            entries.append(
                .button(MenuButton(title: "Set Up Pictures for AI Apps…", action: .openAIApps))
            )
        } else if range.apps.isEmpty {
            entries.append(.info(startAppFirst))
        } else {
            entries.append(
                .submenu(
                    shareTitle,
                    range.apps.map { app in
                        let isAlone = range.apps.count { $0.kind == app.kind } == 1
                        return .button(
                            MenuButton(
                                title: isAlone
                                    ? "With \(app.kind.displayName) (\(app.launcher.identifier))…"
                                    : "With \(app.kind.displayName) from \(app.signature)…",
                                action: .sharePictures(app)
                            )
                        )
                    }
                )
            )
            if let note = range.note { entries.append(.info(note)) }
        }
        if !range.sent.isEmpty {
            entries.append(
                .submenu(
                    range.sent.count == 1
                        ? "1 Picture Sent to AI Apps"
                        : "\(range.sent.count) Pictures Sent to AI Apps",
                    range.sent.reversed().map { sent in
                        let app =
                            VisualClientKind(rawValue: sent.kind)?.displayName ?? "an AI app"
                        return .info(
                            "Screen at \(PictureRange.time(sent.capturedAt)), sent to \(app) at "
                                + PictureRange.time(sent.sentAt)
                                + (sent.times > 1 ? ", \(sent.times) times" : "")
                        )
                    }
                )
            )
        }
        return entries
    }
}
