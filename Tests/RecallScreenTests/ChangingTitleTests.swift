import CoreGraphics
import Foundation
import RecallCore
import Testing

@testable import RecallScreen

private let display = CGRect(x: 0, y: 0, width: 1_000, height: 800)
private let place = CGRect(x: 100, y: 100, width: 600, height: 500)
private let terminal: Int32 = 10
private let terminalID = "com.apple.Terminal"
private let frames = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")

private final class Terminal: @unchecked Sendable {
    private let lock = NSLock()
    private var title = "codex"
    private var instant = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { instant } }
    var windows: [OnScreenWindow] {
        lock.withLock {
            [OnScreenWindow(windowID: 400, processID: terminal, title: title, frame: place)]
        }
    }

    func show(_ title: String) { lock.withLock { self.title = title } }
    func pass(_ duration: Duration) { lock.withLock { instant += duration } }
}

private func plan(clearing title: String?, app: String = terminalID) -> CaptureFilterPlan {
    var plan = CaptureFilterPlan(
        includedProcessIDs: [terminal],
        exceptedWindowIDs: title == nil ? [400] : []
    )
    plan.titleCheckedProcessIDs = [terminal]
    plan.bundleIDs = [terminal: app]
    plan.clearedWindows = title.map { [400: $0] } ?? [:]
    return plan
}

private func makeFlow(_ screen: Terminal, exclusions: ExclusionList = .defaults) -> FrameFlow {
    FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: exclusions,
        ledger: FrameLedger(now: { screen.now }, write: { _ in }),
        listWindows: { screen.windows },
        now: { screen.now }
    )
}

private func arrive(on flow: FrameFlow, _ screen: Terminal) {
    var frame = squareFrame(x: 10, at: 0)
    frame.heldAt = screen.now
    _ = flow.arrived(frame, onDisplayAt: display)
}

private func isKept(_ frame: ScreenFrame, _ screen: Terminal, app: String) -> Bool {
    FrontWindowJudge.verdict(
        windows: screen.windows,
        ownProcessID: 1,
        filter: frame.filter,
        exclusions: .defaults,
        unreadAddress: .leaveOut,
        app: {
            FrontApp(
                processID: $0,
                bundleID: app,
                name: "Terminal",
                isBrowser: false
            )
        },
        read: { _, window in FrontWindowRead(title: window.title, page: nil) },
        arrived: frame.arrivedFront
    ) == .eligible
}

private func picturesKept(
    app: String = terminalID,
    titles: (Int) -> String
) async -> Int {
    let screen = Terminal()
    screen.show(titles(0))
    let flow = makeFlow(screen)
    await flow.started(plan: plan(clearing: titles(0), app: app), displays: [1])
    var kept = 0
    for step in 1...300 {
        screen.pass(.milliseconds(100))
        screen.show(titles(step))
        if step % 10 == 5 { arrive(on: flow, screen) }
        guard step % 20 == 0 else { continue }
        let began = screen.now
        let checked = plan(clearing: titles(step), app: app)
        screen.pass(.milliseconds(50))
        screen.show(titles(step + 1))
        let released = await flow.surveyed(startedAt: began, plan: checked, displays: [1]) { _ in
            true
        }
        .released
        kept += released.filter { isKept($0, screen, app: app) }.count
    }
    return kept
}

@Test func onlySpinnersAndDigitsMayChange() {
    let same = [
        ("⠋ codex", "⠙ codex"), ("codex", "⠙ codex"), ("✳ Fix it", "⠂ Fix it"),
        ("9% done", "10% done"), ("Timer 1:00", "Timer 0:59"),
        ("~ — ⠋ x — 80×24", "~ — ⠼ x — 80×24"),
        ("| build", "/ build"), ("- build", "\\ build"), ("build +", "build"), ("a - b", "a b"),
        ("Thinking", "Thinking."), ("Thinking..", "Thinking..."), ("Thinking…", "Thinking"),
        ("Thinking.. — 80×24", "Thinking. — 80×24"), ("cd ..", "cd | .."),
        ("Building…⠋", "Building…"), ("Thinking⠋...", "Thinking..."), ("⠋- x", "- x"),
        ("⠋ |", "⠙ |"), ("⠋ -", "⠙ -"), ("cd .", "cd"),
        ("[ ! ] Action Required | Fix it | app", "[ . ] Action Required | Fix it | app"),
        ("~ — [ ! ] Fix it — 80×24", "~ — [ . ] Fix it — 80×24"),
    ]
    let different = [
        ("bash", "zsh"), ("notes 1", "Private 1"), ("⠋", "⠙"), ("", "⠙"), ("⠋ a", "⠋ A"),
        ("1 a", "a"), ("a/b", "a b"), ("a-b", "a b"), ("a-b", "ab"), ("a /b", "a b"),
        ("cd ..", "cd"), ("a.txt", "atxt"), ("a..b", "ab"), ("v1.", "v1"), ("...", ""),
        ("|", "/"), ("-- a", "a"), ("(a)", "a"), ("[ ! ] a", "a"), ("[!] a", "[.] a"),
        ("Wow!", "Wow"), ("a!b", "ab"), ("!! a", "a"), ("!", "."), ("a ..", "a"),
        ("a !b", "a b"), ("cd ..", "cd ."), ("[ ! ] a", "( ! ) a"), ("[ ! ] a", "[ x ] a"),
        ("a _ b", "a b"),
    ]
    for (title, checked) in same {
        #expect(ChangingTitle.onlySpinsOrCounts(title, since: checked, inTerminal: true))
        #expect(ChangingTitle.onlySpinsOrCounts(checked, since: title, inTerminal: true))
    }
    for (title, checked) in different {
        #expect(!ChangingTitle.onlySpinsOrCounts(title, since: checked, inTerminal: true))
        #expect(!ChangingTitle.onlySpinsOrCounts(checked, since: title, inTerminal: true))
    }
    #expect(ChangingTitle.onlySpinsOrCounts("⠋", since: "⠋", inTerminal: true))
}

@Test func aFastSpinnerOrACountdownCostsNoPictures() async {
    #expect(await picturesKept { "\(frames[$0 % frames.count]) codex" } == 30)
    #expect(await picturesKept { "Tea in \((1_000 - $0) / 10)" } == 30)
}

@Test func growingDotsAndTurningLinesCostNoPictures() async {
    let lines = Array("|/-\\")
    #expect(await picturesKept { "\(lines[$0 % lines.count]) codex" } == 30)
    #expect(await picturesKept { "Thinking" + String(repeating: ".", count: $0 % 4) } == 30)
    #expect(
        await picturesKept {
            "[ \($0 / 10 % 2 == 0 ? "!" : ".") ] Action Required | Fix login bug | app"
        } == 30
    )
}

@Test func newSignsCountOnlyInTerminals() async {
    let editor = "com.example.editor"
    let lines = Array("|/-\\")
    #expect(await picturesKept(app: editor) { "\(lines[$0 % lines.count]) build" } == 0)
    #expect(
        await picturesKept(app: editor) {
            "Thinking" + String(repeating: ".", count: $0 % 4)
        } == 0
    )
    #expect(await picturesKept(app: editor) { "\(frames[$0 % frames.count]) build" } == 30)
    #expect(await picturesKept(app: editor) { "Tea in \((1_000 - $0) / 10)" } == 30)

    let shown = OnScreenWindow(windowID: 400, processID: terminal, title: "| a", frame: place)
    var now = shown
    now.title = "/ a"
    func isStill(before: Set<Int32>, after: Set<Int32>) -> Bool {
        FrontWindowStamp(shown, ordinary: [terminal], terminals: before)
            .isStill(FrontWindowStamp(now, ordinary: [terminal], terminals: after))
    }
    #expect(isStill(before: [terminal], after: [terminal]))
    #expect(!isStill(before: [terminal], after: []))
    #expect(!isStill(before: [], after: [terminal]))
}

@Test func aTerminalInFrontOnAnotherScreenIsStillATerminal() async {
    let screen = Terminal()
    let otherDisplay = CGRect(x: 2_000, y: 0, width: 1_000, height: 800)
    for (app, isTerminal) in [(terminalID, true), ("com.example.editor", false)] {
        let flow = makeFlow(screen)
        await flow.started(plan: plan(clearing: "codex", app: app), displays: [1, 2])
        screen.pass(.seconds(6))
        let ticket = flow.gate.ticket(
            onDisplay: 2,
            at: otherDisplay,
            requestedAt: screen.now
        )
        #expect(ticket?.front.isTerminal == isTerminal)
    }
}

private let signsThatHide = [
    ("Private - Browsing", "Private Browsing", ExclusionList.defaults),
    (
        "Work secret", "Work - secret",
        ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: ["Work - secret"])
    ),
    (
        "Work secret", "Work secret\u{2026}",
        ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: ["secret\u{2026}"])
    ),
    (
        "Room 4", "Room 5",
        ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: ["Room 5"])
    ),
]

@Test(arguments: signsThatHide)
func aSignThatMakesATitlePrivateNeverGetsIn(
    _ open: String,
    _ hidden: String,
    _ exclusions: ExclusionList
) async {
    #expect(ChangingTitle.onlySpinsOrCounts(hidden, since: open, inTerminal: true))
    #expect(!exclusions.isPrivateWindow(title: open))
    let screen = Terminal()
    screen.show(open)
    let flow = makeFlow(screen, exclusions: exclusions)
    await flow.started(plan: plan(clearing: open), displays: [1])
    screen.pass(.seconds(6))
    #expect(flow.gate.ticket(onDisplay: 1, at: display, requestedAt: screen.now) != nil)
    arrive(on: flow, screen)
    #expect(flow.held.count == 1)

    screen.pass(.milliseconds(100))
    screen.show(hidden)
    #expect(flow.gate.ticket(onDisplay: 1, at: display, requestedAt: screen.now) == nil)
    arrive(on: flow, screen)
    #expect(flow.held.count == 1)
    #expect(flow.ledger.snapshot.drops[.unjudgedWindow] == 1)
}

private let signsNearAPrivateWord = [
    ("Work - secret", "Work | secret", "Work \\ secret"),
    ("work - SECRET", "| Work secret", "/ Work secret"),
    ("secret\u{2026}", "a secret.", "a secret"),
    (". b", "a b", "a\u{2026} b"),
    ("-", "a | b", "a / b"),
    ("[ ! ] secret", "[ . ] secret", "[ | ] secret"),
    ("Room!", "Room | a", "Room . a"),
]

@Test(arguments: signsNearAPrivateWord)
func aTitleOneSignAwayFromAPrivateWordNeedsANewCheck(
    _ word: String,
    _ checked: String,
    _ now: String
) async {
    let hiding = ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: [word])
    #expect(!hiding.isPrivateWindow(title: checked) && !hiding.isPrivateWindow(title: now))
    #expect(ChangingTitle.onlySpinsOrCounts(now, since: checked, inTerminal: true))
    for (exclusions, held) in [(hiding, 0), (ExclusionList.defaults, 1)] {
        let screen = Terminal()
        screen.show(checked)
        let flow = makeFlow(screen, exclusions: exclusions)
        await flow.started(plan: plan(clearing: checked), displays: [1])
        screen.pass(.seconds(6))
        screen.show(now)
        arrive(on: flow, screen)
        #expect(flow.held.count == held)
    }
}

@Test func aSignInFrontDoesNotCoverAPrivateTitle() {
    let shown = OnScreenWindow(windowID: 400, processID: terminal, title: "| a", frame: place)
    var now = shown
    now.title = "/ a"
    func verdict(_ read: String) -> FrontWindowVerdict {
        FrontWindowJudge.verdict(
            windows: [now],
            ownProcessID: 1,
            filter: nil,
            exclusions: .defaults,
            unreadAddress: .leaveOut,
            app: {
                FrontApp(
                    processID: $0,
                    bundleID: terminalID,
                    name: "Terminal",
                    isBrowser: false
                )
            },
            read: { _, _ in FrontWindowRead(title: read, page: nil) },
            arrived: FrontWindowStamp(
                shown,
                ordinary: [terminal],
                terminals: [terminal]
            )
        )
    }
    let hidden = FrontWindowBlock(reason: .privateWindow, app: "Terminal")
    #expect(verdict("/ a") == .eligible)
    #expect(verdict("a Private Browsing") == .excluded(hidden))
}

@Test func aTitleWithNewWordsEveryTimeStillCostsPictures() async {
    #expect(await picturesKept { "codex " + String(repeating: "x", count: $0 % 7 + 1) } == 0)
}

@Test func aWindowThatTurnsPrivateBetweenTwoSpinsNeverGetsIn() async {
    let screen = Terminal()
    screen.show("⠋ codex")
    let flow = makeFlow(screen)
    await flow.started(plan: plan(clearing: "⠋ codex"), displays: [1])
    screen.pass(.milliseconds(100))
    screen.show("⠙ codex")
    arrive(on: flow, screen)
    #expect(flow.held.count == 1)

    screen.pass(.milliseconds(100))
    screen.show("⠹ Private Browsing")
    arrive(on: flow, screen)
    #expect(flow.held.count == 1)
    #expect(flow.ledger.snapshot.drops[.unjudgedWindow] == 1)

    screen.pass(.milliseconds(100))
    screen.show("⠸ codex")
    let released = await flow.surveyed(
        startedAt: screen.now,
        plan: plan(clearing: nil),
        displays: [1]
    ) { _ in true }
    .released
    #expect(released.isEmpty)
    #expect(flow.held.count == 0)
}
