import Foundation
import Observation
import RecallKit
import RecallServer

struct VisualSession: Equatable, Identifiable {
    let id: UUID
    let kind: VisualClientKind
    let registration: UUID
    let launcher: VisualCodeIdentity

    init?(_ connection: VisualRecipient) {
        guard let kind = VisualClientKind(rawValue: connection.client.kind) else { return nil }
        self.kind = kind
        id = connection.session
        registration = connection.registration
        launcher = connection.client.launcher
    }

    var hostLabel: String? {
        ShareRecipient.signed("\(launcher.identifier) (\(launcher.team))")
    }
}

enum VisualSessionState: Equatable {
    case incompatible, unchecked, unproven, review, ready, denied, range
}

enum VisualSaved: Equatable {
    case unreadable
    case saved(VisualRegistration?)
}

struct VisualStatus: Equatable {
    let title: String
    let next: String?
}

enum VisualChoice: Equatable {
    case off, unknown, ask, automatic, range

    var label: String {
        switch self {
        case .off: "Images off"
        case .unknown: "Can’t check"
        case .ask: "Ask before sharing images"
        case .automatic: "Share images automatically"
        case .range: "Only what you share"
        }
    }
}

struct VisualLauncherGroup: Equatable, Identifiable {
    let kind: VisualClientKind
    let launcher: VisualCodeIdentity
    let label: String
    let sessions: [VisualSession]
    let state: VisualSessionState

    var id: String { "\(kind.rawValue) \(launcher.team) \(launcher.identifier)" }
}

private struct VisualNoticeBasis: Equatable {
    let saved: VisualSaved
    let live: [VisualSession]
}

@MainActor
@Observable
final class VisualAccessModel {
    private let connections: () -> [VisualRecipient]
    private let lookupIssues: () -> [UUID: VisualLookupIssue]
    private let outcomeSource: () -> [UUID: VisualOutcome]
    private let checkSource: () -> [UUID: VisualCheckResult]
    private let pendingSource: () -> Set<UUID>
    private let permissionChanged: (UUID) -> Void
    private let registrations: VisualRegistrations
    private let recall: URL
    private let endSession: (UUID) -> Void
    let sharesOpenRange: Bool
    private let closeRange: (VisualClientKind) -> Void
    private(set) var sessions: [VisualSession] = []
    private(set) var outdated: [VisualSession] = []
    private(set) var imageHints: [UUID: String] = [:]
    private(set) var outcomes: [UUID: VisualOutcome] = [:]
    private(set) var checks: [UUID: VisualCheckResult] = [:]
    private(set) var registered: [VisualClientKind: VisualRegistration] = [:]
    private(set) var unreadable: Set<VisualClientKind> = []
    private var noticeBasis: VisualNoticeBasis?
    private(set) var shown = false
    private var refreshQueued = false
    private(set) var pending: Set<UUID> = []
    private(set) var setup: (kind: VisualClientKind, text: String)?
    private(set) var notice: (kind: VisualClientKind, text: String)?

    init(
        connections: @escaping () -> [VisualRecipient],
        registrations: VisualRegistrations,
        recall: URL,
        permissionChanged: @escaping (UUID) -> Void,
        endSession: @escaping (UUID) -> Void,
        lookupIssues: @escaping () -> [UUID: VisualLookupIssue] = { [:] },
        outcomes: @escaping () -> [UUID: VisualOutcome] = { [:] },
        checks: @escaping () -> [UUID: VisualCheckResult] = { [:] },
        pending: @escaping () -> Set<UUID> = { [] },
        sharesOpenRange: Bool = false,
        closeRange: @escaping (VisualClientKind) -> Void = { _ in }
    ) {
        self.sharesOpenRange = sharesOpenRange
        self.closeRange = closeRange
        self.connections = connections
        self.lookupIssues = lookupIssues
        self.outcomeSource = outcomes
        self.checkSource = checks
        self.pendingSource = pending
        self.permissionChanged = permissionChanged
        self.registrations = registrations
        self.recall = recall
        self.endSession = endSession
    }

    func open() {
        shown = true
        refresh()
    }

    func hide() {
        shown = false
    }

    func changed() {
        guard shown, !refreshQueued else { return }
        refreshQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            guard self.shown else { return }
            self.refresh()
        }
    }

    func refresh() {
        var found: [VisualClientKind: VisualRegistration] = [:]
        var failed: Set<VisualClientKind> = []
        for kind in VisualClientKind.allCases {
            do {
                found[kind] = try registrations.registration(for: kind)
            } catch {
                failed.insert(kind)
            }
        }
        registered = found
        unreadable = failed
        let live = connections().compactMap(VisualSession.init)
            .sorted { $0.id.uuidString < $1.id.uuidString }
        sessions = live.filter { found[$0.kind]?.id == $0.registration }
        outdated = live.filter { found[$0.kind]?.id != $0.registration }
        let active = Set(sessions.map(\.id))
        imageHints = lookupIssues().filter { active.contains($0.key) }.mapValues(Self.hint)
        outcomes = outcomeSource().filter { active.contains($0.key) }
        let ready = Set(
            sessions.filter { [.ready, .range].contains(state(of: $0)) }.map(\.id)
        )
        checks = checkSource().filter { ready.contains($0.key) }
        pending = pendingSource().intersection(active)
        if let notice, noticeBasis != basis(notice.kind) {
            self.notice = nil
            noticeBasis = nil
        }
    }

    private func basis(_ kind: VisualClientKind) -> VisualNoticeBasis {
        VisualNoticeBasis(saved: saved(kind), live: sessions(for: kind))
    }

    func saved(_ kind: VisualClientKind) -> VisualSaved {
        unreadable.contains(kind) ? .unreadable : .saved(registered[kind])
    }

    func sessions(for kind: VisualClientKind) -> [VisualSession] {
        (sessions + outdated).filter { $0.kind == kind }
    }

    func state(of session: VisualSession) -> VisualSessionState {
        guard !unreadable.contains(session.kind) else { return .unchecked }
        guard sessions.contains(session) else { return .incompatible }
        guard session.hostLabel != nil else { return .unproven }
        guard !sharesOpenRange else { return .range }
        guard let grant = registered[session.kind]?.fullAccess else { return .review }
        return Self.matches(grant, session.launcher) ? .ready : .denied
    }

    func choice(_ kind: VisualClientKind) -> VisualChoice {
        guard !unreadable.contains(kind) else { return .unknown }
        guard let entry = registered[kind] else { return .off }
        guard !sharesOpenRange else { return .range }
        return entry.fullAccess == nil ? .ask : .automatic
    }

    func groups(for kind: VisualClientKind) -> [VisualLauncherGroup] {
        guard !unreadable.contains(kind) else { return [] }
        let verified = sessions.filter { $0.kind == kind && $0.hostLabel != nil }
        var order: [VisualCodeIdentity] = []
        for session in verified where !order.contains(session.launcher) {
            order.append(session.launcher)
        }
        return order.compactMap { launcher in
            let members = verified.filter { $0.launcher == launcher }
            guard let first = members.first, let label = first.hostLabel else { return nil }
            return VisualLauncherGroup(
                kind: kind,
                launcher: launcher,
                label: label,
                sessions: members,
                state: state(of: first)
            )
        }
        .sorted { $0.label < $1.label }
    }

    func soleCandidate(_ kind: VisualClientKind) -> VisualLauncherGroup? {
        let eligible = groups(for: kind).filter { $0.state == .review }
        return choice(kind) == .ask && eligible.count == 1 ? eligible.first : nil
    }

    func latestCheck(_ kind: VisualClientKind) -> VisualCheckResult? {
        sessions.filter { $0.kind == kind }.compactMap { checks[$0.id] }
            .max { Self.checkTime($0) < Self.checkTime($1) }
    }

    func latestOutcome(_ kind: VisualClientKind) -> VisualOutcome? {
        sessions.filter { $0.kind == kind }.compactMap { outcomes[$0.id] }.max { $0.at < $1.at }
    }

    func hints(_ kind: VisualClientKind) -> [String] {
        Array(Set(sessions.filter { $0.kind == kind }.compactMap { imageHints[$0.id] })).sorted()
    }

    func status(_ kind: VisualClientKind) -> VisualStatus {
        let name = kind.displayName
        guard !unreadable.contains(kind) else {
            return VisualStatus(
                title:
                    "Recall can’t read the \(name) image setting, so it can’t tell whether access is on. Until it can, Recall refuses \(name) screen images.",
                next: "Choose Check Again. If it keeps failing, choose Turn Off Images."
            )
        }
        guard let entry = registered[kind] else {
            return VisualStatus(
                title: "\(name) can’t get screen images. Text access, set above, isn’t affected.",
                next: "To share screen images, choose Set Up."
            )
        }
        let owner = sharesOpenRange ? nil : entry.fullAccess.flatMap(Self.label)
        let all = groups(for: kind)
        let start =
            kind == .t3
            ? "Open the T3 Code project that has this server and start a new thread."
            : "Start a new \(name) session."
        if sessions.contains(where: { $0.kind == kind && pending.contains($0.id) }) {
            return VisualStatus(
                title: "\(name) asked for an image. It’s waiting for your review.",
                next: "Choose Approve once or Cancel in Recall’s image preview."
            )
        }
        guard !all.isEmpty else {
            let others = sessions(for: kind)
            if !others.isEmpty {
                return VisualStatus(
                    title: others.contains { state(of: $0) == .unproven }
                        ? "Connected, but Recall can’t verify which app started the session. It can’t get images."
                        : "A session from an older setup is connected. It can’t get images.",
                    next: start
                )
            }
            return VisualStatus(
                title: owner.map {
                    "No \(name) session is connected. Sessions started by \($0) will get images automatically."
                }
                    ?? "No \(name) session is connected.",
                next: start
            )
        }
        if sharesOpenRange {
            return VisualStatus(
                title:
                    "Connected. It gets pictures only after you share the last 10 minutes with it in Recall’s menu.",
                next: nil
            )
        }
        if all.contains(where: { $0.state == .ready }) {
            let read: Bool
            if case .confirmed = latestCheck(kind) { read = true } else { read = false }
            return VisualStatus(
                title: "Ready. Recall checked this on this Mac without sending a screen image.",
                next: read
                    ? nil
                    : "To confirm \(name) can read images, ask it to check Recall image access."
            )
        }
        if let owner {
            let others = all.map(\.label).joined(separator: ", ")
            return VisualStatus(
                title:
                    "The connected session was started by \(others), which doesn’t have full access. Only \(owner) does.",
                next:
                    "Start \(name) from \(owner), or choose Ask Before Sharing and then allow the new launcher."
            )
        }
        if all.count > 1 {
            return VisualStatus(
                title:
                    "Sessions from \(all.count) different launchers are connected. Each image needs your review.",
                next: "Choose which launcher gets full access. Recall won’t pick one for you."
            )
        }
        return VisualStatus(
            title: "Connected. Each image needs your review before it’s shared.",
            next: nil
        )
    }

    nonisolated static func allowDisclosure(_ kind: VisualClientKind, launcher: String) -> String {
        "Full access shares recorded screen images, which can show passwords and messages, "
            + "with \(kind.displayName) and its model provider without asking. It covers "
            + "\(scope(kind)) started by \(launcher). You can turn it off at any time."
    }

    nonisolated static func automaticDisclosure(_ kind: VisualClientKind, launcher: String)
        -> String
    {
        "Recorded screen images, which can show passwords and messages, go to "
            + "\(kind.displayName) and its model provider without asking, for \(scope(kind)) "
            + "started by \(launcher)."
    }

    nonisolated static func scope(_ kind: VisualClientKind) -> String {
        switch kind {
        case .t3: "T3 Code sessions in every project where this server is added"
        case .claudeCode: "Claude Code sessions in all your projects"
        case .codex: "Codex sessions in all your projects"
        }
    }

    func allowFullAccess(_ group: VisualLauncherGroup) {
        refresh()
        guard
            let session = sessions.first(where: { current in
                current.hostLabel != nil && group.sessions.contains(current)
            })
        else {
            say(
                group.kind,
                "Sessions from \(group.label) changed or ended. Nothing was changed. Start a new session and try again."
            )
            return
        }
        allowFullAccess(session)
    }

    nonisolated static func sessionNote(_ state: VisualSessionState) -> String {
        switch state {
        case .incompatible:
            "Uses an older setup. It can’t get images. End it and start a new session."
        case .unchecked:
            "Recall can’t read this app’s image setting, so this session can’t get images right now."
        case .unproven:
            "Unverified app. Recall can’t show who started this session, so it can’t get images."
        case .review:
            "Asks before sharing images."
        case .ready:
            "Full access. Images are sent without asking."
        case .range:
            "Gets pictures only from a range you share."
        case .denied:
            "Access denied. This launcher doesn’t have full access."
        }
    }

    nonisolated static func outcomeNote(_ status: VisualAttemptStatus) -> String? {
        switch status {
        case .delivered:
            "Last image request: sent. Recall can’t tell whether the app received it."
        case .interrupted, .unconfirmed:
            "Last image may be only partly sent. Recall can’t confirm it arrived."
        case .failed:
            "Last image wasn’t sent."
        case .declined:
            "The last request was declined or couldn’t be prepared. No image from it was sent."
        case .expired:
            "The last image request ran out of time. No image from it was sent."
        case .revoked:
            "An access change stopped the last image request. No image from it was sent."
        case .cancelled:
            "The last request was cancelled or replaced. No image from it was sent."
        case .awaiting, .approved, .delivering, .sending, .disconnected:
            nil
        }
    }

    nonisolated static func checkNote(_ result: VisualCheckResult) -> String {
        switch result {
        case .issued:
            "Test card sent when the app asked. It contains no recording. Not confirmed yet."
        case .confirmed:
            "Test card confirmed. The app read a generated card. Whether it gets a real image still depends on what was recorded."
        case .mismatched:
            "Test card not confirmed. The app’s answer didn’t match. It can ask for a new card."
        case .expired:
            "Test card not confirmed. The app didn’t answer in time. If it can’t view images, it can’t use screen images."
        }
    }

    nonisolated static func checkSymbol(_ result: VisualCheckResult) -> String {
        switch result {
        case .confirmed: "checkmark.seal"
        case .issued: "clock"
        case .mismatched, .expired: "exclamationmark.circle"
        }
    }

    nonisolated static func turnOffNote(_ choice: VisualChoice) -> String? {
        switch choice {
        case .automatic:
            "Ask Before Sharing keeps this setup. Turn Off Images removes it, so using images again needs a new setup."
        case .ask, .unknown, .range:
            "Turn Off Images removes this setup, so using images again needs a new setup."
        case .off:
            nil
        }
    }

    nonisolated static func checkTime(_ result: VisualCheckResult) -> Date {
        switch result {
        case .issued(let at), .confirmed(let at), .mismatched(let at), .expired(let at): at
        }
    }

    nonisolated private static func hint(_ issue: VisualLookupIssue) -> String {
        switch issue {
        case .noMatch:
            "No picture then. The range you shared has none near that time."
        case .unverified:
            "Unverified recording. Recall couldn’t verify these saved frames for sharing. Check Hidden from AI. For new recordings, turn on Save Screen Video and Steady Video Sampling."
        case .foreground:
            "Unverified recording. Recall couldn’t confirm which app was in front. Try an interval when you stayed in one app."
        case .severalDisplays:
            "Several displays. The app didn’t say which display it wanted, so Recall listed them and shared nothing. It can ask again for one display."
        case .withheld:
            "No eligible image. No image passed all the recording and privacy checks. Try a different time."
        }
    }

    func allowFullAccess(_ session: VisualSession) {
        let kind = session.kind
        refresh()
        let current: VisualRegistration?
        do {
            current = try registrations.registration(for: kind)
        } catch {
            say(kind, Self.unreadNote(kind, "Nothing was changed."))
            return
        }
        guard let current, current.id == session.registration, sessions.contains(session),
            let host = session.hostLabel
        else {
            say(
                kind,
                "This session changed or ended. Nothing was changed. Start a new session and try again."
            )
            return
        }
        if let grant = current.fullAccess {
            say(
                kind,
                Self.matches(grant, session.launcher)
                    ? "Full access is already on for \(host)."
                    : "Full access belongs to a different launcher. Choose Ask Before Sharing first."
            )
            return
        }
        let grant = VisualImageGrant(
            team: session.launcher.team,
            identifier: session.launcher.identifier
        )
        guard save(grant, for: current) else { return }
        switch saved(kind) {
        case .unreadable:
            say(kind, Self.unreadNote(kind, "Recall can’t confirm the change."))
        case .saved(let entry) where entry?.id == current.id && entry?.fullAccess == grant:
            say(
                kind,
                sessions.contains(session)
                    ? "Full access is on for \(host)."
                    : "Full access is on for \(host). That session has ended. The next one from it gets images without asking."
            )
        case .saved:
            say(
                kind,
                "Recall couldn’t confirm the change. The setting changed again. Check it and try again."
            )
        }
    }

    func stopFullAccess(_ kind: VisualClientKind) {
        let current: VisualRegistration?
        do {
            current = try registrations.registration(for: kind)
        } catch {
            refresh()
            say(
                kind,
                Self.unreadNote(kind, "Recall can’t tell whether full access is on.")
                    + " To stop all \(kind.displayName) images, choose Turn Off Images."
            )
            return
        }
        guard let current else {
            refresh()
            say(kind, "Images are off for \(kind.displayName). Nothing was changed.")
            return
        }
        guard current.fullAccess != nil else {
            refresh()
            say(kind, "Full access is already off. Each image needs your review.")
            return
        }
        guard save(nil, for: current) else { return }
        switch saved(kind) {
        case .unreadable:
            say(kind, Self.unreadNote(kind, "Recall can’t confirm full access is off."))
        case .saved(let entry) where entry == nil || entry?.fullAccess == nil:
            say(
                kind,
                entry == nil
                    ? Self.removedNote(kind) : "Full access is off. Each image needs your review."
            )
        case .saved:
            say(
                kind,
                "Recall couldn’t confirm the change. The setting changed again. Check it and try again."
            )
        }
    }

    private func save(_ grant: VisualImageGrant?, for registration: VisualRegistration) -> Bool {
        do {
            try registrations.setFullAccess(grant, for: registration)
        } catch {
            refresh()
            say(
                registration.kind,
                "Recall couldn’t change image access. Nothing was changed. Check the current setting and try again."
            )
            return false
        }
        permissionChanged(registration.id)
        refresh()
        return true
    }

    func end(_ session: VisualSession) {
        endSession(session.id)
        refresh()
        say(session.kind, "Session ended. To stop future sessions, choose Turn Off Images.")
    }

    func showSetup(_ kind: VisualClientKind) {
        refresh()
        guard !unreadable.contains(kind) else {
            say(kind, Self.unreadNote(kind, "Recall didn’t create a new setup."))
            return
        }
        do {
            let text = try setupText(kind)
            setup = (kind, text)
            refresh()
            if notice?.kind == kind {
                notice = nil
                noticeBasis = nil
            }
        } catch {
            refresh()
            say(kind, "Recall couldn’t save the \(kind.displayName) setup. Try again.")
        }
    }

    private func setupText(_ kind: VisualClientKind) throws -> String {
        switch kind {
        case .codex:
            return VisualLaunch.codexConnectCommand(
                recall: recall,
                dataDirectory: registrations.dataDirectory
            )
        case .t3:
            return try launch(kind).t3Entry
        case .claudeCode:
            return try launch(kind).claudeCommand
        }
    }

    private func launch(_ kind: VisualClientKind) throws -> VisualLaunch {
        VisualLaunch(
            recall: recall,
            dataDirectory: registrations.dataDirectory,
            registration: try registrations.register(kind, now: Date())
        )
    }

    func remove(_ kind: VisualClientKind) {
        if setup?.kind == kind { setup = nil }
        var changed = true
        do {
            try registrations.revoke(kind)
        } catch {
            changed = false
        }
        closeRange(kind)
        let ending = connections().filter { $0.client.kind == kind.rawValue }.map(\.session)
        ending.forEach(endSession)
        refresh()
        switch (changed, saved(kind)) {
        case (true, .saved(.none)):
            say(kind, Self.removedNote(kind))
        case (_, .unreadable):
            say(
                kind,
                "Recall ended open \(kind.displayName) sessions. "
                    + Self.unreadNote(kind, "Recall can’t confirm images are off.")
            )
        default:
            say(
                kind,
                "Recall ended open \(kind.displayName) sessions but couldn’t confirm the setting is off. Choose Turn Off Images again."
            )
        }
    }

    func checkAgain() {
        refresh()
    }

    func closeSetup() {
        setup = nil
        refresh()
    }

    private func say(_ kind: VisualClientKind, _ text: String) {
        notice = (kind, text)
        noticeBasis = basis(kind)
    }

    nonisolated static func unreadNote(_ kind: VisualClientKind, _ outcome: String) -> String {
        "Recall can’t read the \(kind.displayName) image setting. \(outcome) "
            + "Recall refuses its screen images until it can read it. Choose Check Again."
    }

    private static func matches(_ grant: VisualImageGrant, _ launcher: VisualCodeIdentity) -> Bool {
        grant.team == launcher.team && grant.identifier == launcher.identifier
    }

    nonisolated static func label(_ grant: VisualImageGrant) -> String? {
        ShareRecipient.signed("\(grant.identifier) (\(grant.team))")
    }

    static func setupHeading(_ kind: VisualClientKind) -> String {
        switch kind {
        case .t3:
            "T3 Code setup. Add this MCP server in one T3 Code project. "
                + "Recall doesn’t change T3 Code settings."
        case .claudeCode:
            "Claude Code setup. Run this once in Terminal. It adds "
                + "\(VisualLaunch.serverName) for your user across Claude Code projects. "
                + "If Claude Code says it already exists, compare it using claude mcp get "
                + "\(VisualLaunch.serverName). One with a different registration ID is out of "
                + "date. To replace it, run claude mcp remove --scope user "
                + "\(VisualLaunch.serverName), then run this again."
        case .codex:
            "Codex setup. Run this once in Terminal. It checks Codex’s MCP settings, then adds "
                + "\(VisualLaunch.serverName) for your Codex user across projects. "
                + VisualLaunch.codexTextAccess
                + " It gets pictures only after you share the last 10 minutes with it in Recall’s menu."
        }
    }

    static func removedNote(_ kind: VisualClientKind) -> String {
        let removed =
            "Images are off for \(kind.displayName). Recall refuses its screen image sessions. "
        switch kind {
        case .t3, .claudeCode:
            return removed + "Also remove \(VisualLaunch.serverName) from its MCP settings."
        case .codex:
            return removed + "If the \(VisualLaunch.serverName) entry belongs to this setup, "
                + "also run codex mcp remove \(VisualLaunch.serverName)."
        }
    }
}
