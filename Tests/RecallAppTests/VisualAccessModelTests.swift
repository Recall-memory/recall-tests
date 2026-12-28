import Foundation
import RecallKit
import Testing

@testable import RecallApp
@testable import RecallServer

@MainActor
private final class Ended {
    var ids: [UUID] = []
    var changed: [UUID] = []
    var connections: [VisualRecipient] = []
    var issues: [UUID: VisualLookupIssue] = [:]
    var outcomes: [UUID: VisualOutcome] = [:]
    var afterSave: () -> Void = {}
    var closed: [VisualClientKind] = []

    @discardableResult
    func connect(
        _ registration: VisualRegistration,
        host: String = "com.example.host",
        team: String = "TEAMID1234"
    ) -> UUID {
        let id = UUID()
        let launcher = VisualCodeIdentity(team: team, identifier: host)
        connections.append(
            VisualRecipient(
                client: VisualClient(kind: registration.kind.rawValue, launcher: launcher),
                registration: registration.id,
                session: id
            )
        )
        return id
    }
}

@MainActor
private func makeModel(
    _ ended: Ended,
    recall: URL = URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall")
) throws -> (
    VisualAccessModel, VisualRegistrations, URL
) {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: { ended.connections },
        registrations: store,
        recall: recall,
        permissionChanged: {
            ended.changed.append($0)
            ended.afterSave()
        },
        endSession: { id in
            ended.ids.append(id)
            ended.connections.removeAll { $0.session == id }
        },
        lookupIssues: { ended.issues },
        outcomes: { ended.outcomes },
        closeRange: { ended.closed.append($0) }
    )
    return (model, store, root)
}

@MainActor
@Test func imageLookupHintsAppearOnlyForTheAffectedConnectedSession() throws {
    let ended = Ended()
    let (model, _, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    model.showSetup(.t3)
    let registration = try #require(model.registered[.t3])
    let session = ended.connect(registration)
    let other = ended.connect(registration)
    ended.issues = [session: .unverified, UUID(): .noMatch]
    model.refresh()
    #expect(model.imageHints.count == 1)
    #expect(model.imageHints[session]?.contains("Steady Video Sampling") == true)
    #expect(model.imageHints[other] == nil)
    ended.issues = [session: .severalDisplays]
    model.refresh()
    #expect(model.imageHints[session]?.contains("display") == true)
    let connected = try #require(model.sessions.first { $0.id == session })
    model.end(connected)
    #expect(model.imageHints.isEmpty)
}

@MainActor
@Test func visualSetupShowsTheEntryAndRemovalEndsSessions() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    model.refresh()
    #expect(model.registered.isEmpty)

    model.showSetup(.t3)
    let registration = try #require(model.registered[.t3])
    #expect(model.setup?.kind == .t3)
    #expect(model.setup?.text.contains(registration.id.uuidString) == true)
    #expect(model.setup?.text.contains("mcp-visual") == true)

    let id = ended.connect(registration)
    model.refresh()
    #expect(model.sessions.map(\.id) == [id])
    #expect(model.sessions.first?.hostLabel == "com.example.host (TEAMID1234)")
    #expect(model.registered[.t3]?.fullAccess == nil)

    model.remove(.t3)
    #expect(ended.ids == [id])
    #expect(model.registered[.t3] == nil)
    #expect(model.setup == nil)
    #expect(model.sessions.isEmpty)
    #expect(store.owner(of: registration.id) == nil)
}

@MainActor
@Test func codexSetupShowsTheQuotedConnectCommandWithoutRegistering() throws {
    let ended = Ended()
    let (model, _, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }

    model.showSetup(.codex)

    #expect(model.setup?.kind == .codex)
    #expect(
        model.setup?.text
            == "'/Applications/Recall.app/Contents/MacOS/recall' connect --client codex "
            + "--visual --data-dir '\(root.path)'"
    )
    #expect(model.registered[.codex] == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    #expect(model.notice == nil)

    let heading = VisualAccessModel.setupHeading(.codex)
    #expect(heading.contains("Codex"))
    #expect(heading.contains("text tools"))
    #expect(heading.contains("transcripts"))
    #expect(heading.contains("only after you share the last 10 minutes"))
    #expect(!heading.contains("Claude"))
    #expect(heading != VisualAccessModel.setupHeading(.claudeCode))

    let cli = VisualRegistrations(dataDirectory: root)
    let registration = try cli.register(.codex, now: .now)
    model.closeSetup()
    #expect(model.setup == nil)
    #expect(model.registered[.codex]?.id == registration.id)
}

@MainActor
@Test func codexSetupQuotesAnAwkwardRecallPath() throws {
    let ended = Ended()
    let recall = URL(fileURLWithPath: "/Apps/It's Recall.app/Contents/MacOS/recall")
    let (model, _, root) = try makeModel(ended, recall: recall)
    defer { try? FileManager.default.removeItem(at: root) }

    model.showSetup(.codex)

    let text = try #require(model.setup?.text)
    #expect(text.hasPrefix(#"'/Apps/It'\''s Recall.app/Contents/MacOS/recall' connect "#))
    #expect(!text.contains("claude"))
}

@MainActor
@Test func fullAccessAppliesToOnlyTheChosenRegistrationAndLauncher() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let codex = try store.register(.codex, now: Date())
    let t3 = try store.register(.t3, now: Date())
    let id = ended.connect(codex, host: "codex")
    ended.connect(t3)
    model.refresh()
    let connected = try #require(model.sessions.first(where: { $0.id == id }))
    model.allowFullAccess(connected)
    let saved = try #require(try store.registration(for: .codex))
    #expect(saved.fullAccess?.identifier == "codex")
    #expect(saved.fullAccess?.team == "TEAMID1234")
    #expect(model.registered[.codex] == saved)
    #expect(ended.changed == [codex.id])
    #expect(try store.registration(for: .t3) == t3)
    model.remove(.codex)
    #expect(ended.ids == [id])
    #expect(model.notice?.kind == .codex)
    #expect(model.notice?.text.contains("codex mcp remove recall-visual") == true)
    #expect(store.owner(of: codex.id) == nil)
    #expect(store.owner(of: t3.id) == .t3)
    #expect(try store.register(.codex, now: Date()).fullAccess == nil)
}

@MainActor
@Test func aDisconnectedOrUnreadableSessionCannotGrantFutureAccess() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let registration = try store.register(.claudeCode, now: .now)
    let id = ended.connect(registration)
    model.refresh()
    let old = try #require(model.sessions.first)
    model.end(old)
    model.allowFullAccess(old)
    #expect(ended.ids == [id])
    #expect(model.sessions.isEmpty)
    ended.connect(registration, host: "bad\nlabel")
    model.refresh()
    model.allowFullAccess(try #require(model.sessions.first))
    #expect(try store.registration(for: .claudeCode)?.fullAccess == nil)
    #expect(ended.changed.isEmpty)
}

@MainActor
@Test func fullAccessCanBeRemovedWhileDisconnected() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.codex, now: .now)
    ended.connect(entry, host: "codex")
    model.refresh()
    let session = try #require(model.sessions.first)
    model.allowFullAccess(session)
    model.end(session)
    let saved = try #require(model.registered[.codex])
    #expect(saved.fullAccess != nil)
    model.stopFullAccess(.codex)
    #expect(try store.registration(for: .codex)?.fullAccess == nil)
    #expect(ended.changed == [entry.id, entry.id])
}

@MainActor
@Test func eachClientShowsOneTruthfulStatusAndNextStep() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    model.refresh()
    for kind in VisualClientKind.allCases {
        #expect(model.choice(kind) == .off)
        #expect(model.status(kind).title.contains("Text access, set above, isn’t affected"))
        #expect(model.status(kind).next?.contains("Set Up") == true)
    }

    let t3 = try store.register(.t3, now: .now)
    model.refresh()
    #expect(model.choice(.t3) == .ask)
    #expect(model.status(.t3).title == "No T3 Code session is connected.")
    #expect(model.status(.t3).next?.contains("T3 Code project") == true)
    #expect(model.choice(.codex) == .off)

    ended.connect(t3)
    model.refresh()
    let session = try #require(model.sessions(for: .t3).first)
    #expect(model.state(of: session) == .review)
    #expect(model.status(.t3).title.contains("Each image needs your review"))
    #expect(model.soleCandidate(.t3)?.sessions == [session])
    #expect(model.sessions(for: .codex).isEmpty)

    model.allowFullAccess(session)
    #expect(model.state(of: session) == .ready)
    #expect(model.choice(.t3) == .automatic)
    #expect(model.status(.t3).title.contains("without sending a screen image"))
    #expect(model.status(.t3).next?.contains("check Recall image access") == true)
    #expect(model.status(.t3).next?.contains("check_screen_image_access") == false)

    model.end(session)
    #expect(
        model.status(.t3).title.hasPrefix("No T3 Code session is connected. Sessions started by")
    )

    ended.connect(t3, host: "bad\nlabel")
    model.refresh()
    let unproven = try #require(model.sessions(for: .t3).first)
    #expect(model.state(of: unproven) == .unproven)
    #expect(VisualAccessModel.sessionNote(.unproven).hasPrefix("Unverified app"))
    #expect(model.status(.t3).title.contains("can’t verify which app"))
}

@MainActor
@Test func repeatedAllowAndTurnOffClicksAreIdempotent() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.claudeCode, now: .now)
    ended.connect(entry)
    model.refresh()
    let session = try #require(model.sessions.first)

    model.allowFullAccess(session)
    let grant = try #require(try store.registration(for: .claudeCode)?.fullAccess)
    model.allowFullAccess(session)
    model.allowFullAccess(session)
    #expect(try store.registration(for: .claudeCode)?.fullAccess == grant)
    #expect(ended.changed == [entry.id])
    #expect(model.notice?.kind == .claudeCode)
    #expect(model.notice?.text.contains("already on") == true)

    model.stopFullAccess(.claudeCode)
    model.stopFullAccess(.claudeCode)
    #expect(try store.registration(for: .claudeCode)?.fullAccess == nil)
    #expect(ended.changed == [entry.id, entry.id])
    #expect(model.notice?.text.contains("already off") == true)
    #expect(model.state(of: session) == .review)
}

@MainActor
@Test func aReplacedRegistrationRefusesAStaleClickAndShowsTheOldSessionAsIncompatible() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try store.register(.codex, now: .now)
    ended.connect(first, host: "codex")
    model.refresh()
    let stale = try #require(model.sessions.first)

    try store.revoke(.codex)
    let second = try store.register(.codex, now: .now)
    model.allowFullAccess(stale)

    #expect(try store.registration(for: .codex) == second)
    #expect(ended.changed.isEmpty)
    #expect(model.notice?.text.contains("Nothing was changed") == true)
    #expect(model.sessions.isEmpty)
    #expect(model.sessions(for: .codex) == [stale])
    #expect(model.state(of: stale) == .incompatible)
    #expect(model.status(.codex).title.contains("older setup"))
}

@MainActor
@Test func aDifferentSignedLauncherIsDeniedAndCannotTakeOverTheGrant() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.t3, now: .now)
    let owner = ended.connect(entry, host: "com.example.host")
    model.refresh()
    model.allowFullAccess(try #require(model.sessions.first { $0.id == owner }))
    let grant = try #require(try store.registration(for: .t3)?.fullAccess)

    let otherTeam = ended.connect(entry, host: "com.example.host", team: "OTHERTEAM1")
    let otherApp = ended.connect(entry, host: "com.example.other")
    model.refresh()
    for id in [otherTeam, otherApp] {
        let session = try #require(model.sessions.first { $0.id == id })
        #expect(model.state(of: session) == .denied)
        model.allowFullAccess(session)
        #expect(model.notice?.text.contains("different launcher") == true)
    }
    #expect(try store.registration(for: .t3)?.fullAccess == grant)
    #expect(ended.changed == [entry.id])

    let owned = try #require(model.sessions.first { $0.id == owner })
    model.end(owned)
    model.refresh()
    #expect(model.status(.t3).title.contains("doesn’t have full access"))
    #expect(model.status(.t3).next?.contains("Ask Before Sharing") == true)

    let reconnect = ended.connect(entry, host: "com.example.host")
    model.refresh()
    let again = try #require(model.sessions.first { $0.id == reconnect })
    #expect(model.state(of: again) == .ready)
    #expect(model.status(.t3).title.hasPrefix("Ready."))
}

@MainActor
@Test func aSuccessfulSaveIsCheckedAgainstTheStoreAndTheLiveSession() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.codex, now: .now)
    let id = ended.connect(entry, host: "codex")
    model.refresh()
    let session = try #require(model.sessions.first)

    ended.afterSave = { ended.connections.removeAll { $0.session == id } }
    model.allowFullAccess(session)
    #expect(try store.registration(for: .codex)?.fullAccess != nil)
    #expect(model.notice?.text.contains("That session has ended") == true)

    model.stopFullAccess(.codex)
    ended.afterSave = {}
    let next = ended.connect(entry, host: "codex")
    model.refresh()
    let live = try #require(model.sessions.first { $0.id == next })
    ended.afterSave = { _ = try? store.revoke(.codex) }
    model.allowFullAccess(live)
    #expect(model.notice?.text.contains("couldn’t confirm") == true)
    #expect(model.registered[.codex] == nil)
    #expect(model.choice(.codex) == .off)
}

@MainActor
@Test func removedAccessStopsImagesAndLateClicksCannotRestoreIt() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.claudeCode, now: .now)
    ended.connect(entry)
    model.refresh()
    let session = try #require(model.sessions.first)
    model.allowFullAccess(session)
    #expect(ended.closed.isEmpty)
    model.remove(.claudeCode)
    #expect(ended.closed == [.claudeCode])
    #expect(model.notice?.kind == .claudeCode)
    #expect(model.notice?.text.hasPrefix("Images are off for Claude Code") == true)

    model.allowFullAccess(session)
    model.stopFullAccess(.claudeCode)
    #expect(try store.registration(for: .claudeCode) == nil)
    #expect(model.notice?.text == "Images are off for Claude Code. Nothing was changed.")
    #expect(ended.changed == [entry.id])
    let fresh = try store.register(.claudeCode, now: .now)
    #expect(fresh.fullAccess == nil)
}

@MainActor
@Test func setupAndNoticesStayWithTheirOwnClient() throws {
    let ended = Ended()
    let (model, _, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    for kind in VisualClientKind.allCases {
        let heading = VisualAccessModel.setupHeading(kind)
        #expect(heading.hasPrefix("\(kind.displayName) setup."))
        for other in VisualClientKind.allCases where other != kind {
            #expect(!heading.contains(other.displayName))
        }
        let disclosure = VisualAccessModel.allowDisclosure(kind, launcher: "app.example (TEAM)")
        #expect(disclosure.contains("passwords"))
        #expect(disclosure.contains("model provider"))
        #expect(disclosure.contains("project"))
        #expect(disclosure.contains("turn it off"))
        #expect(disclosure.contains("app.example (TEAM)"))
        let automatic = VisualAccessModel.automaticDisclosure(kind, launcher: "app.example (TEAM)")
        #expect(automatic.contains("passwords"))
        #expect(automatic.contains("without asking"))
        #expect(automatic.contains(kind.displayName))
    }
    #expect(VisualAccessModel.setupHeading(.t3).contains("doesn’t change T3 Code settings"))

    model.showSetup(.claudeCode)
    #expect(model.setup?.kind == .claudeCode)
    #expect(model.setup?.text.hasPrefix("claude mcp") == true)
    model.showSetup(.t3)
    #expect(model.setup?.kind == .t3)
    #expect(model.setup?.text.contains("claude") == false)
    model.remove(.codex)
    #expect(model.notice?.kind == .codex)
    #expect(model.setup?.kind == .t3)
}

@MainActor
@Test func deliveryIsReportedAsSentNeverAsReceivedAndOnlyForLiveSessions() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.t3, now: .now)
    let live = ended.connect(entry)
    let gone = UUID()
    ended.outcomes = [
        live: VisualOutcome(status: .delivered, at: .now),
        gone: VisualOutcome(status: .delivered, at: .now),
    ]
    model.refresh()
    #expect(Set(model.outcomes.keys) == [live])

    let statuses: [VisualAttemptStatus] = [
        .delivered, .interrupted, .unconfirmed, .failed, .declined, .expired, .revoked,
        .cancelled, .disconnected,
    ]
    for status in statuses {
        let note = VisualAccessModel.outcomeNote(status)?.lowercased() ?? ""
        #expect(!note.contains("received") || note.contains("can’t tell whether"))
        #expect(!note.contains("decoded"))
        #expect(!note.contains("opened"))
    }
    #expect(
        VisualAccessModel.outcomeNote(.delivered)?.contains(
            "can’t tell whether the app received it"
        )
            == true
    )
    #expect(VisualAccessModel.outcomeNote(.disconnected) == nil)
    #expect(VisualAccessModel.outcomeNote(.sending) == nil)
}

@MainActor
@Test func testCardResultsStaySeparateFromGrantsAndOnlyAConfirmedCardDropsTheAsk() throws {
    let ended = Ended()
    var checks: [UUID: VisualCheckResult] = [:]
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: { ended.connections },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { _ in },
        endSession: { id in ended.connections.removeAll { $0.session == id } },
        checks: { checks }
    )
    let entry = try store.register(.t3, now: .now)
    let id = ended.connect(entry)
    checks = [id: .confirmed(.now), UUID(): .confirmed(.now)]
    model.refresh()
    #expect(model.checks.isEmpty)
    let session = try #require(model.sessions.first)
    #expect(model.soleCandidate(.t3) != nil)

    model.allowFullAccess(session)
    #expect(Set(model.checks.keys) == [id])
    #expect(model.status(.t3).next == nil)
    for result: VisualCheckResult in [.issued(.now), .mismatched(.now), .expired(.now)] {
        checks = [id: result]
        model.refresh()
        #expect(model.status(.t3).next?.contains("check Recall image access") == true)
        #expect(VisualAccessModel.checkNote(result).hasPrefix("Test card"))
        #expect(
            VisualAccessModel.checkNote(result).contains("Not confirmed")
                || VisualAccessModel.checkNote(result).contains("not confirmed")
        )
    }
    #expect(
        VisualAccessModel.checkNote(.confirmed(.now)).contains("still depends on what was recorded")
    )
    #expect(!VisualAccessModel.checkNote(.issued(.now)).contains("confirmed."))

    let other = ended.connect(entry, host: "com.example.other", team: "OTHERTEAM1")
    ended.connections.removeAll { $0.session == id }
    checks = [other: .confirmed(.now)]
    model.refresh()
    #expect(model.status(.t3).title.contains("doesn’t have full access"))
}

@MainActor
private func settingFile(_ root: URL, _ kind: VisualClientKind) -> URL {
    root.appendingPathComponent("visual-\(kind.rawValue).json")
}

@MainActor
@Test func anUnreadableSettingIsNeverReportedAsOffAndRecoversWhenReadable() throws {
    let ended = Ended()
    var checks: [UUID: VisualCheckResult] = [:]
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: { ended.connections },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { ended.changed.append($0) },
        endSession: { ended.ids.append($0) },
        checks: { checks }
    )
    let entry = try store.register(.codex, now: .now)
    let id = ended.connect(entry, host: "codex")
    model.refresh()
    model.allowFullAccess(try #require(model.sessions.first))
    let granted = try #require(try store.registration(for: .codex))
    let good = try Data(contentsOf: settingFile(root, .codex))
    checks = [id: .confirmed(.now)]
    model.refresh()
    #expect(model.checks[id] != nil)
    #expect(model.notice?.text.hasPrefix("Full access is on") == true)

    let broken = Data("{not json".utf8)
    try broken.write(to: settingFile(root, .codex), options: .atomic)
    model.refresh()
    #expect(model.unreadable == [.codex])
    #expect(model.notice == nil)
    #expect(model.checks.isEmpty)
    #expect(model.choice(.codex) == .unknown)
    #expect(model.status(.codex).title.contains("can’t read the Codex image setting"))
    #expect(model.status(.codex).title.contains("refuses Codex screen images"))
    #expect(model.status(.codex).next?.contains("Check Again") == true)
    let stuck = try #require(model.sessions(for: .codex).first)
    #expect(model.state(of: stuck) == .unchecked)
    #expect(model.choice(.t3) == .off)

    model.allowFullAccess(stuck)
    #expect(model.notice?.text.contains("Nothing was changed") == true)
    model.stopFullAccess(.codex)
    #expect(model.notice?.text.contains("can’t tell whether full access is on") == true)
    #expect(model.notice?.text.contains("Turn Off Images") == true)
    model.showSetup(.codex)
    #expect(model.setup == nil)
    #expect(model.notice?.text.contains("didn’t create a new setup") == true)
    #expect(try Data(contentsOf: settingFile(root, .codex)) == broken)
    #expect(ended.changed == [entry.id])
    #expect(ended.ids.isEmpty)

    try good.write(to: settingFile(root, .codex), options: .atomic)
    model.checkAgain()
    #expect(model.unreadable.isEmpty)
    #expect(model.notice == nil)
    #expect(model.registered[.codex] == granted)
    #expect(model.status(.codex).title.hasPrefix("Ready."))
    #expect(model.checks[id] != nil)
}

@MainActor
@Test func turningImagesOffStillWorksOnAnUnreadableSettingWithoutRegisteringAgain() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let t3 = try store.register(.t3, now: .now)
    let codex = try store.register(.codex, now: .now)
    let wrongKind = try Data(contentsOf: settingFile(root, .t3))
    try wrongKind.write(to: settingFile(root, .codex), options: .atomic)
    let live = ended.connect(codex, host: "codex")
    model.refresh()
    #expect(model.unreadable == [.codex])

    model.remove(.codex)
    #expect(ended.ids == [live])
    #expect(!FileManager.default.fileExists(atPath: settingFile(root, .codex).path))
    #expect(model.unreadable.isEmpty)
    #expect(model.notice?.text == VisualAccessModel.removedNote(.codex))
    #expect(try store.registration(for: .t3) == t3)
    #expect(model.registered[.codex] == nil)

    let target = root.appendingPathComponent("elsewhere.json")
    try Data("{}".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(
        at: settingFile(root, .claudeCode),
        withDestinationURL: target
    )
    model.remove(.claudeCode)
    #expect(model.unreadable.contains(.claudeCode))
    #expect(model.notice?.kind == .claudeCode)
    #expect(model.notice?.text.contains("can’t confirm images are off") == true)
    #expect(model.notice?.text.hasPrefix("Images are off") == false)
    #expect(try Data(contentsOf: target) == Data("{}".utf8))
}

@MainActor
@Test func aNoticeDisappearsWhenTheSavedSettingChangesUnderIt() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.t3, now: .now)
    ended.connect(entry)
    model.refresh()
    model.allowFullAccess(try #require(model.sessions.first))
    #expect(model.notice?.text.hasPrefix("Full access is on") == true)
    model.refresh()
    #expect(model.notice?.text.hasPrefix("Full access is on") == true)

    let granted = try #require(try store.registration(for: .t3))
    try store.setFullAccess(nil, for: granted)
    model.refresh()
    #expect(model.notice == nil)

    model.remove(.t3)
    #expect(model.notice?.text.hasPrefix("Images are off for T3 Code") == true)
    _ = try store.register(.t3, now: .now)
    model.refresh()
    #expect(model.notice == nil)

    model.remove(.claudeCode)
    #expect(model.notice?.kind == .claudeCode)
    try Data("{not json".utf8).write(to: settingFile(root, .claudeCode), options: .atomic)
    model.refresh()
    #expect(model.notice == nil)
}

@MainActor
@Test func allowingFullAccessIsOneDeliberateChangeForOneAppOnly() throws {
    let ended = Ended()
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: { ended.connections },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { ended.changed.append($0) },
        endSession: { ended.ids.append($0) }
    )
    let claude = try store.register(.claudeCode, now: .now)
    let codex = try store.register(.codex, now: .now)
    ended.connect(claude)
    ended.connect(codex, host: "codex")
    model.refresh()
    let others = try Data(contentsOf: settingFile(root, .codex))
    let before = ended.connections
    let session = try #require(model.sessions.first { $0.kind == .claudeCode })
    model.allowFullAccess(session)
    #expect(ended.changed == [claude.id])
    #expect(ended.ids.isEmpty)
    #expect(ended.connections == before)
    #expect(try Data(contentsOf: settingFile(root, .codex)) == others)
    #expect(model.registered[.codex]?.fullAccess == nil)
    #expect(model.state(of: try #require(model.sessions.first { $0.kind == .codex })) == .review)
}

@MainActor
@Test func repeatedSessionsFromOneLauncherShareOneDecision() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.claudeCode, now: .now)
    let first = ended.connect(entry)
    let second = ended.connect(entry)
    model.refresh()
    let groups = model.groups(for: .claudeCode)
    #expect(groups.count == 1)
    #expect(Set(groups.first?.sessions.map(\.id) ?? []) == [first, second])
    let sole = try #require(model.soleCandidate(.claudeCode))
    #expect(sole.label == "com.example.host (TEAMID1234)")

    ended.connections.removeAll { $0.session == first }
    model.allowFullAccess(sole)
    #expect(ended.changed == [entry.id])
    #expect(model.choice(.claudeCode) == .automatic)
    #expect(model.groups(for: .claudeCode).map(\.state) == [.ready])
    #expect(model.notice?.text.hasPrefix("Full access is on for com.example.host") == true)

    let third = ended.connect(entry)
    model.refresh()
    #expect(model.notice == nil)
    #expect(model.groups(for: .claudeCode).first?.sessions.map(\.id).contains(third) == true)
    #expect(model.groups(for: .claudeCode).count == 1)
}

@MainActor
@Test func aLauncherOrSessionChangeClearsANoticeEvenWithoutASettingChange() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.claudeCode, now: .now)
    let owner = ended.connect(entry, host: "com.example.terminal")
    model.refresh()
    model.allowFullAccess(try #require(model.soleCandidate(.claudeCode)))
    let saved = try Data(contentsOf: settingFile(root, .claudeCode))
    #expect(model.notice?.text.hasPrefix("Full access is on") == true)

    ended.connections.removeAll { $0.session == owner }
    ended.connect(entry, host: "com.example.other", team: "OTHERTEAM1")
    model.refresh()
    #expect(try Data(contentsOf: settingFile(root, .claudeCode)) == saved)
    #expect(model.notice == nil)
    #expect(model.choice(.claudeCode) == .automatic)
    #expect(model.groups(for: .claudeCode).map(\.state) == [.denied])
    #expect(model.status(.claudeCode).title.contains("com.example.other (OTHERTEAM1)"))
    #expect(model.status(.claudeCode).title.contains("Only com.example.terminal (TEAMID1234)"))
    #expect(model.soleCandidate(.claudeCode) == nil)
}

@MainActor
@Test func aGrantConflictNeverMovesFullAccessToAnotherLauncher() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.codex, now: .now)
    ended.connect(entry, host: "codex")
    model.refresh()
    model.allowFullAccess(try #require(model.soleCandidate(.codex)))
    let grant = try #require(try store.registration(for: .codex)?.fullAccess)
    ended.connect(entry, host: "codex.other")
    model.refresh()
    let other = try #require(model.groups(for: .codex).first { $0.state == .denied })
    model.allowFullAccess(other)
    #expect(try store.registration(for: .codex)?.fullAccess == grant)
    #expect(model.notice?.text.contains("different launcher") == true)
    #expect(model.notice?.text.contains("Ask Before Sharing") == true)
    #expect(ended.changed == [entry.id])

    model.stopFullAccess(.codex)
    let switched = try #require(
        model.groups(for: .codex).first { $0.label.hasPrefix("codex.other") }
    )
    #expect(model.soleCandidate(.codex) == nil)
    model.allowFullAccess(switched)
    #expect(try store.registration(for: .codex)?.fullAccess?.identifier == "codex.other")
}

@MainActor
@Test func ambiguousLaunchersEachNeedTheirOwnChoiceAndAVanishedGroupIsRefused() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.t3, now: .now)
    ended.connect(entry, host: "com.example.host")
    ended.connect(entry, host: "com.example.host", team: "OTHERTEAM1")
    let gone = ended.connect(entry, host: "com.example.third")
    model.refresh()
    let groups = model.groups(for: .t3)
    #expect(groups.count == 3)
    #expect(Set(groups.map(\.label)).count == 3)
    #expect(groups.allSatisfy { $0.state == .review })
    #expect(model.soleCandidate(.t3) == nil)
    #expect(model.status(.t3).title.contains("3 different launchers"))
    #expect(model.status(.t3).next?.contains("won’t pick one") == true)

    let vanished = try #require(groups.first { $0.label.hasPrefix("com.example.third") })
    ended.connections.removeAll { $0.session == gone }
    model.allowFullAccess(vanished)
    #expect(try store.registration(for: .t3)?.fullAccess == nil)
    #expect(model.notice?.text.contains("changed or ended. Nothing was changed") == true)
    #expect(ended.changed.isEmpty)

    let chosen = try #require(model.groups(for: .t3).first { $0.label.contains("OTHERTEAM1") })
    model.allowFullAccess(chosen)
    let grant = try #require(try store.registration(for: .t3)?.fullAccess)
    #expect(grant.team == "OTHERTEAM1")
    #expect(grant.identifier == "com.example.host")
    #expect(model.groups(for: .t3).filter { $0.state == .ready }.map(\.label) == [chosen.label])
}

@MainActor
@Test func onlyAnActualPendingRequestIsShownAsWaitingForReview() throws {
    let ended = Ended()
    var pending: Set<UUID> = []
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: { ended.connections },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { _ in },
        endSession: { _ in },
        pending: { pending }
    )
    let entry = try store.register(.t3, now: .now)
    let id = ended.connect(entry)
    pending = [UUID()]
    model.refresh()
    #expect(model.pending.isEmpty)
    #expect(!model.status(.t3).title.contains("waiting for your review"))
    #expect(VisualAccessModel.sessionNote(.review) == "Asks before sharing images.")
    pending = [id]
    model.refresh()
    #expect(model.pending == [id])
    #expect(model.status(.t3).title.contains("waiting for your review"))
    #expect(model.status(.t3).next?.contains("Approve once") == true)
}

@MainActor
@Test func aDelayedChoiceFromAReplacedSetupNeverEnablesTheNewOne() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try store.register(.t3, now: .now)
    ended.connect(first)
    model.refresh()
    let shown = try #require(model.soleCandidate(.t3))

    model.remove(.t3)
    let replacement = try store.register(.t3, now: .now)
    let newer = ended.connect(replacement)
    model.refresh()
    #expect(model.soleCandidate(.t3)?.sessions.map(\.id) == [newer])
    model.allowFullAccess(shown)
    #expect(try store.registration(for: .t3)?.fullAccess == nil)
    #expect(try store.registration(for: .t3)?.id == replacement.id)
    #expect(ended.changed.isEmpty)
    #expect(model.notice?.text.contains("Nothing was changed") == true)
}

@MainActor
@Test func aChoiceStillWorksWhileOneShownSessionRemainsAndReconnectsKeepTheGrant() throws {
    let ended = Ended()
    let (model, store, root) = try makeModel(ended)
    defer { try? FileManager.default.removeItem(at: root) }
    let entry = try store.register(.codex, now: .now)
    let gone = ended.connect(entry, host: "codex")
    let kept = ended.connect(entry, host: "codex")
    model.refresh()
    let shown = try #require(model.soleCandidate(.codex))
    #expect(Set(shown.sessions.map(\.id)) == [gone, kept])

    ended.connections.removeAll { $0.session == gone }
    let stranger = ended.connect(entry, host: "codex")
    model.allowFullAccess(shown)
    #expect(try store.registration(for: .codex)?.fullAccess?.identifier == "codex")
    #expect(ended.changed == [entry.id])

    ended.connections.removeAll { $0.session == kept || $0.session == stranger }
    let back = ended.connect(entry, host: "codex")
    model.refresh()
    let session = try #require(model.sessions.first { $0.id == back })
    #expect(model.state(of: session) == .ready)
    #expect(model.choice(.codex) == .automatic)
    #expect(ended.changed == [entry.id])
}

@MainActor
@Test func outcomeNotesNameNoActorAndNeverInventAReplacement() {
    let declined = VisualAccessModel.outcomeNote(.declined) ?? ""
    #expect(
        declined
            == "The last request was declined or couldn’t be prepared. No image from it was sent."
    )
    #expect(!declined.contains("You"))
    let cancelled = VisualAccessModel.outcomeNote(.cancelled) ?? ""
    #expect(cancelled == "The last request was cancelled or replaced. No image from it was sent.")
    #expect(VisualAccessModel.checkSymbol(.confirmed(.now)) == "checkmark.seal")
    for result: VisualCheckResult in [.issued(.now), .mismatched(.now), .expired(.now)] {
        #expect(!VisualAccessModel.checkSymbol(result).contains("checkmark"))
    }
    #expect(VisualAccessModel.checkNote(.issued(.now)).contains("no recording"))
    #expect(VisualAccessModel.turnOffNote(.off) == nil)
    for choice: VisualChoice in [.ask, .automatic, .unknown] {
        #expect(VisualAccessModel.turnOffNote(choice)?.contains("needs a new setup") == true)
    }
    #expect(
        VisualAccessModel.turnOffNote(.automatic)?.hasPrefix("Ask Before Sharing keeps") == true
    )
}

@MainActor
@Test func aClosedPanelSkipsRefreshWorkAndAnOpenOneCoalescesUpdates() async throws {
    let ended = Ended()
    var reads = 0
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let model = VisualAccessModel(
        connections: {
            reads += 1
            return ended.connections
        },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { _ in },
        endSession: { _ in }
    )
    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
    model.changed()
    model.changed()
    await settle()
    #expect(reads == 0)
    #expect(model.registered.isEmpty)

    model.open()
    #expect(reads == 1)
    _ = try store.register(.t3, now: .now)
    model.changed()
    model.changed()
    model.changed()
    await settle()
    #expect(reads == 2)
    #expect(model.choice(.t3) == .ask)

    model.hide()
    _ = try store.revoke(.t3)
    model.changed()
    await settle()
    #expect(reads == 2)
    #expect(model.choice(.t3) == .ask)
}

@MainActor
private final class GateLink {
    weak var model: VisualAccessModel?
}

@MainActor
private func linkedPanel(check: Duration, root: URL) throws -> (
    VisualAccessModel, VisualGate, VisualConnection
) {
    let store = VisualRegistrations(dataDirectory: root)
    let relay = VisualCodeIdentity(team: "RELAYTEAM1", identifier: "recall.relay")
    let link = GateLink()
    var limits = VisualSharingService.limits
    limits.check = check
    limits.sharesOpenRange = false
    let gate = VisualGate(
        trust: VisualRegisteredTrust(relay: relay, registrations: store),
        origin: VisualCoverageOrigin(),
        locked: { false },
        limits: limits,
        sessionsChanged: { Task { @MainActor in link.model?.changed() } },
        onEvent: VisualSharingService.events({ _ in }, changed: {})
    )
    let model = VisualAccessModel(
        connections: { gate.sessions },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { gate.permissionChanged(registration: $0) },
        endSession: { gate.revoke(session: $0) },
        checks: { gate.checkResults }
    )
    link.model = model
    let entry = try store.register(.claudeCode, now: .now)
    let connection = try gate.attest(
        VisualPeerEvidence(
            transport: .signedRelay,
            nonce: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            observedAt: .now,
            userID: getuid(),
            relay: relay,
            relayProcess: 7 << 32 | 1,
            launcher: VisualCodeIdentity(team: "HOSTTEAM01", identifier: "example.host"),
            launcherProcess: 6 << 32 | 1,
            registration: entry.id
        )
    ).get()
    model.open()
    model.allowFullAccess(try #require(model.soleCandidate(.claudeCode)))
    return (model, gate, connection)
}

@MainActor
private func eventually(
    _ model: VisualAccessModel,
    _ wanted: (VisualCheckResult?) -> Bool
) async -> Bool {
    for _ in 0..<300 {
        if wanted(model.latestCheck(.claudeCode)) { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return false
}

@MainActor
@Test func anOpenPanelFollowsATestCardWithoutAnyoneAskingTheGate() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let (model, gate, connection) = try linkedPanel(check: .seconds(120), root: root)
    #expect(model.choice(.claudeCode) == .automatic)

    #expect(gate.issueCheck("123456", on: connection) == .issued)
    #expect(
        await eventually(model) {
            if case .issued = $0 { true } else { false }
        }
    )
    #expect(gate.answerCheck("123456", on: connection) == .confirmed)
    #expect(
        await eventually(model) {
            if case .confirmed = $0 { true } else { false }
        }
    )
    #expect(model.status(.claudeCode).next == nil)

    #expect(gate.issueCheck("654321", on: connection) == .issued)
    #expect(
        await eventually(model) {
            if case .issued = $0 { true } else { false }
        }
    )
    model.stopFullAccess(.claudeCode)
    #expect(model.latestCheck(.claudeCode) == nil)
    #expect(gate.answerCheck("654321", on: connection) == .noCard)
    #expect(model.choice(.claudeCode) == .ask)
}

@MainActor
@Test func anOpenPanelSeesAnUnansweredTestCardExpireWithoutAnotherCall() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let (model, gate, connection) = try linkedPanel(check: .milliseconds(300), root: root)
    #expect(gate.issueCheck("123456", on: connection) == .issued)
    #expect(
        await eventually(model) {
            if case .expired = $0 { true } else { false }
        }
    )
    #expect(model.status(.claudeCode).title.hasPrefix("Ready."))
    #expect(model.status(.claudeCode).next?.contains("check Recall image access") == true)
}

private final class PanelSleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [(Duration, CheckedContinuation<Void, Never>)] = []
    private var now = ContinuousClock.now

    var clock: ContinuousClock.Instant { lock.withLock { now } }

    func advance(by duration: Duration) { lock.withLock { now = now + duration } }

    func sleep(_ duration: Duration) async {
        await withCheckedContinuation { continuation in
            lock.withLock { held.append((duration, continuation)) }
        }
    }

    func release(_ duration: Duration) async -> Bool {
        for _ in 0..<300 {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let index = held.firstIndex(where: { $0.0 == duration }) else { return nil }
                return held.remove(at: index).1
            }
            if let waiting {
                waiting.resume()
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

@MainActor
@Test func anOpenPanelStopsShowingAReviewOnceItTimesOutOnAnIdleSession() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-access-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let relay = VisualCodeIdentity(team: "RELAYTEAM1", identifier: "recall.relay")
    let sleeps = PanelSleeps()
    let link = GateLink()
    let notify: @Sendable () -> Void = { Task { @MainActor in link.model?.changed() } }
    var limits = VisualSharingService.limits
    limits.sharesOpenRange = false
    let gate = VisualGate(
        trust: VisualRegisteredTrust(relay: relay, registrations: store),
        origin: VisualCoverageOrigin(),
        locked: { false },
        limits: limits,
        sessionsChanged: notify,
        onEvent: VisualSharingService.events({ _ in }, changed: notify),
        clock: { sleeps.clock },
        pause: { await sleeps.sleep($0) }
    )
    var reads = 0
    let model = VisualAccessModel(
        connections: {
            reads += 1
            return gate.sessions
        },
        registrations: store,
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        permissionChanged: { gate.permissionChanged(registration: $0) },
        endSession: { gate.revoke(session: $0) },
        outcomes: { gate.outcomes },
        checks: { gate.checkResults },
        pending: { gate.awaitingReview }
    )
    link.model = model
    let entry = try store.register(.claudeCode, now: .now)
    let connection = try gate.attest(
        VisualPeerEvidence(
            transport: .signedRelay,
            nonce: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            observedAt: sleeps.clock,
            userID: getuid(),
            relay: relay,
            relayProcess: 7 << 32 | 1,
            launcher: VisualCodeIdentity(team: "HOSTTEAM01", identifier: "example.host"),
            launcherProcess: 6 << 32 | 1,
            registration: entry.id
        )
    ).get()
    let session = connection.recipient.session
    model.open()
    func ask() throws {
        let reservation = try #require(gate.reserve(on: connection))
        _ = try #require(
            gate.request(
                .instant(Date().addingTimeInterval(-60)),
                display: nil,
                candidates: [7],
                reservation: reservation
            )
        )
    }
    func settled(_ done: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    let wake = limits.review + .milliseconds(500)

    try ask()
    #expect(await settled { model.pending == [session] })
    #expect(model.status(.claudeCode).title.contains("waiting for your review"))
    sleeps.advance(by: wake)
    #expect(await sleeps.release(wake))
    #expect(await settled { model.pending.isEmpty && model.latestOutcome(.claudeCode) != nil })
    #expect(model.latestOutcome(.claudeCode)?.status == .expired)
    #expect(!model.status(.claudeCode).title.contains("waiting"))
    let note = VisualAccessModel.outcomeNote(.expired) ?? ""
    #expect(note.contains("No image from it was sent"))
    #expect(!note.contains("Last image request: sent"))

    model.hide()
    try ask()
    try? await Task.sleep(for: .milliseconds(300))
    let quiet = reads
    sleeps.advance(by: wake)
    #expect(await sleeps.release(wake))
    try? await Task.sleep(for: .milliseconds(300))
    #expect(reads == quiet)
    #expect(model.pending.isEmpty)
}
