import AppKit
import Darwin
import RecallScreen
import os

nonisolated enum MeetBrowser: String, Sendable {
    case chrome = "com.google.Chrome"
    case safari = "com.apple.Safari"

    init?(audioBundle: String) {
        switch audioBundle {
        case Self.chrome.rawValue, Self.chrome.rawValue + ".helper": self = .chrome
        case "com.apple.WebKit.GPU": self = .safari
        default: return nil
        }
    }

    var hasConnectionSignal: Bool { self == .chrome }
}

nonisolated struct MeetSource: Equatable, Sendable {
    let browser: MeetBrowser
    let pid: Int32
    let audio: Int32

    init(browser: MeetBrowser, pid: Int32, audio: Int32) {
        self.browser = browser
        self.pid = pid
        self.audio = audio
    }

    init?(
        audio: Int32,
        bundle: String,
        apps: (String) -> [Int32] = MeetSource.apps,
        copies: (String) -> Int = MeetSource.copies(of:)
    ) {
        guard let browser = MeetBrowser(audioBundle: bundle) else { return nil }
        let running = Self.running(browser, audio: audio, apps: apps, copies: copies)
        let owner: Int32? =
            switch browser {
            case .chrome: running.first { $0 == audio || $0 == Self.parent(of: audio) }
            case .safari: running.count == 1 ? running[0] : nil
            }
        guard let owner else { return nil }
        self.init(browser: browser, pid: owner, audio: audio)
    }

    static func running(
        _ browser: MeetBrowser,
        audio: Int32,
        apps: (String) -> [Int32] = MeetSource.apps,
        copies: (String) -> Int = MeetSource.copies(of:),
        process: (Int32) -> ZoomCall.Program? = ZoomCall.program,
        wait: () -> Void = { usleep(3_000) },
        log: (String) -> Void = CallApp.note
    ) -> [Int32] {
        let id = browser.rawValue
        let first = apps(id)
        guard first.isEmpty else { return first }
        let open = copies(id)
        guard open > 0 else { return [] }
        let again = CallApp.findAgain(
            audio,
            ask: { _ in
                let found = apps(id)
                return found.count == open ? found : nil
            },
            process: process,
            wait: wait,
            log: log
        )
        return again ?? []
    }

    static func apps(_ id: String) -> [Int32] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).map(\.processIdentifier)
    }

    static func copies(of id: String) -> Int {
        NSWorkspace.shared.runningApplications.count { $0.bundleIdentifier == id }
    }

    static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1
        else { return nil }
        return Int32(info.pbi_ppid)
    }
}

nonisolated struct MeetCheck: Equatable, Sendable {
    var call: MeetingEndpoint?
    var isHidden = false
    var isGap = false
}

nonisolated struct MeetPage: Sendable {
    let room: String
    let look: @Sendable () -> CallPageState
}

nonisolated final class MeetCall: Sendable {
    typealias Find = @Sendable (MeetSource, MeetingAccess) -> MeetPage?

    private struct Work {
        let source: MeetSource
        let page: MeetPage?
        let since: ContinuousClock.Instant
    }

    private struct State {
        var joined: (source: MeetSource, page: MeetPage, checked: ContinuousClock.Instant)?
        var last: (source: MeetSource, live: ContinuousClock.Instant)?
        var seen: ContinuousClock.Instant?
        var looking: (source: MeetSource, since: ContinuousClock.Instant)?
        var looked: ContinuousClock.Instant?

        func call(of source: MeetSource) -> MeetingEndpoint? {
            guard let joined, joined.source == source else { return nil }
            return MeetingEndpoint(app: .meet, pid: source.pid, call: joined.page.room.hashValue)
        }
    }

    static let shared = MeetCall()
    static let site = "https://meet.google.com/"
    static let connectionName = "WebRTC has active PeerConnections"
    static let button = "Leave call"
    static let gap: Duration = .seconds(10)
    static let patience: Duration = .seconds(6)

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> ContinuousClock.Instant
    private let find: Find
    private let run: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        find: @escaping Find = { MeetCall.page(in: $0, access: $1) },
        run: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
            Task.detached(priority: .utility) { work() }
        }
    ) {
        self.now = now
        self.find = find
        self.run = run
    }

    static func room(_ address: String) -> String? {
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "https",
            parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
            parts.host?.lowercased() == "meet.google.com",
            let match = parts.path.lowercased().wholeMatch(
                of: /\/([a-z]{3}-[a-z]{4}-[a-z]{3})\/?/
            )
        else { return nil }
        return String(match.1)
    }

    static func only(_ sources: [MeetSource]) -> MeetSource? {
        sources.count == 1 ? sources[0] : nil
    }

    private static func page(in source: MeetSource, access: MeetingAccess) -> MeetPage? {
        let page = BrowserCallPage.find(
            in: source.pid,
            button: button,
            needsButton: !source.browser.hasConnectionSignal,
            commonTitles: ["meet", "google meet"],
            mayRead: { access.mayRead(windowTitle: $0) },
            room: room
        )
        return page.map { page in MeetPage(room: page.room, look: { page.look() }) }
    }

    func check(
        _ source: MeetSource?,
        playing: Set<Int32> = [],
        connected: Set<Int32>,
        access: () -> MeetingAccess?
    ) -> MeetCheck {
        let instant = now()
        let browser = source?.browser ?? state.withLock { $0.last?.source.browser }
        guard let browser else {
            state.withLock { $0 = State() }
            return MeetCheck()
        }
        let isConnected = source.map {
            !$0.browser.hasConnectionSignal || connected.contains($0.pid)
        }
        guard let access = access(), access.offersMeet(in: browser) else {
            return state.withLock { state in
                let isFresh = state.seen.map { instant - $0 < .seconds(3) } == true
                guard isFresh, isConnected == true, let source, let joined = state.joined,
                    let call = state.call(of: source)
                else {
                    state = State()
                    return MeetCheck()
                }
                state = State(joined: (source, joined.page, instant), seen: instant)
                return MeetCheck(call: call, isHidden: true)
            }
        }
        let (answer, work) = state.withLock { state -> (MeetCheck, Work?) in
            if let seen = state.seen, instant - seen >= .seconds(3) { state = State() }
            state.seen = instant
            guard let source, isConnected == true else {
                let isGap = state.last.map { last in
                    guard !last.source.browser.hasConnectionSignal else {
                        return connected.contains(last.source.pid)
                    }
                    return playing.contains(last.source.pid) || instant - last.live < Self.gap
                }
                state = isGap == true ? State(last: state.last, seen: instant) : State()
                return (MeetCheck(isGap: isGap == true), nil)
            }
            if let joined = state.joined,
                joined.source != source || instant - joined.checked >= Self.patience
            {
                state.joined = nil
                state.looking = nil
                state.looked = joined.source == source ? instant : nil
            }
            let call = state.call(of: source)
            if call != nil { state.last = (source, instant) }
            let answer = MeetCheck(call: call)
            if let looking = state.looking, instant - looking.since < .seconds(10) {
                return (answer, nil)
            }
            let pause: Duration = call == nil ? .seconds(3) : .milliseconds(900)
            if let looked = state.looked, instant - looked < pause { return (answer, nil) }
            state.looking = (source, instant)
            return (answer, Work(source: source, page: state.joined?.page, since: instant))
        }
        if let work { run { [self] in finish(work, access: access) } }
        return answer
    }

    private func finish(_ work: Work, access: MeetingAccess) {
        let found = work.page ?? find(work.source, access)
        let seen = work.page?.look() ?? (found == nil ? .gone : .open)
        let instant = now()
        state.withLock { state in
            guard let looking = state.looking, looking.source == work.source,
                looking.since == work.since
            else { return }
            state.looking = nil
            state.looked = instant
            switch seen {
            case .open: state.joined = found.map { (work.source, $0, work.since) }
            case .gone:
                if work.page != nil { state.looked = nil }
                state.joined = nil
            case .unreadable: break
            }
        }
    }
}
