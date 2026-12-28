import os
import Foundation
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallServer

private final class Ends: VisualListening {
    var closed: [UUID] = []
    var closeAllCount = 0
    var stopCount = 0

    func close(session: UUID) { closed.append(session) }
    func closeAll() { closeAllCount += 1 }
    func stop() { stopCount += 1 }
}

private final class Away: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isAway: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor
private final class Rig {
    let away = Away()
    let gate = VisualTestGate()
    let ends = Ends()
    var made = 0
    var previewed: [Int64] = []
    var isLocked: (@Sendable () -> Bool)?
    var dismissed = 0
    private(set) var service: VisualSharingService?

    init(fails: Bool = false) {
        service = VisualSharingService(
            make: { [unowned self] locked, feed in
                made += 1
                isLocked = locked
                gate.feed = feed
                if fails { throw VisualSharingUnavailable.notInThisBuild }
                return VisualSharingParts(
                    gate: gate,
                    preview: { [unowned self] frame, _ in
                        previewed.append(frame)
                        return .failure(.deleted)
                    },
                    listener: ends
                )
            },
            away: { [away] in away.isAway },
            present: { _ in },
            dismiss: { [unowned self] in dismissed += 1 }
        )
    }
}

@MainActor
@Suite(.serialized)
struct VisualSharingServiceTests {
    @Test func everyGateEventReachesTheCoordinatorAndRefreshesTheAccessPanel() {
        let seen = OSAllocatedUnfairLock(initialState: [VisualEvent]())
        let refreshes = OSAllocatedUnfairLock(initialState: 0)
        let forward = VisualSharingService.events(
            { event in seen.withLock { $0.append(event) } },
            changed: { refreshes.withLock { $0 += 1 } }
        )
        let event = VisualEvent.changed(attempt: UUID(), status: .expired, at: Date())
        forward(event)
        forward(event)
        #expect(seen.withLock { $0 } == [event, event])
        #expect(refreshes.withLock { $0 } == 2)
    }

    @Test func nothingRunsUntilTheSwitchIsOnAndOnlyOnceAfter() throws {
        let rig = Rig()
        let service = try #require(rig.service)
        #expect(service.state == .off)
        #expect(rig.made == 0)
        service.apply(enabled: false)
        #expect(rig.made == 0)
        service.apply(enabled: true)
        service.apply(enabled: true)
        #expect(service.state == .on)
        #expect(rig.made == 1)
        service.quit()
    }

    @Test func thisBuildOffersScreenImagesButStartsThemOnlyAfterTheSwitchIsSaved() throws {
        #expect(AppDelegate.screenImageOrigin is VisualCoverageOrigin)
        #expect(AppDelegate.screenImageRelayShipped)
        #expect(AppDelegate.screenImagesOffered)
        #expect(AppDelegate.screenImagesWanted(saved: false) == false)
        #expect(AppDelegate.screenImagesWanted(saved: true))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-offered-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let choice = ScreenImagesChoice(dataDirectory: directory)
        #expect(AppDelegate.launchChoice(choice) == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        var state = MenuState()
        state.screenImagesOffered = AppDelegate.screenImagesOffered
        let row = SettingsSection.aiApps.entries(for: state).contains {
            if case .button(let button) = $0 {
                return button.action == .toggleScreenImages && !button.isChecked
            }
            return false
        }
        #expect(row)
    }

    @Test func aMissingOrReplacedDatabaseCountsAsLocked() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-visual-gone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(RecallDatabase.fileName)
        #expect(VisualSharingService.lockedOrGone({ false }, dataDirectory: directory) == nil)
        try Data("one".utf8).write(to: file)
        let unlockedCheck = VisualSharingService.lockedOrGone({ false }, dataDirectory: directory)
        let lockedCheck = VisualSharingService.lockedOrGone({ true }, dataDirectory: directory)
        let locked = try #require(unlockedCheck)
        let alwaysLocked = try #require(lockedCheck)
        #expect(locked() == false)
        #expect(alwaysLocked())
        let moved = directory.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: file, to: moved)
        #expect(locked())
        try Data("two".utf8).write(to: file)
        #expect(locked())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: moved, to: file)
        #expect(locked() == false)
    }

    @Test func onlyRegionsTheOpenRangeAndTheRateDifferFromTheUsualLimits() {
        let limits = VisualSharingService.limits
        let base = VisualLimits()
        #expect(limits.regions)
        #expect(!base.regions)
        #expect(limits.attestation == base.attestation && limits.review == base.review)
        #expect(limits.fetch == base.fetch && limits.wait == base.wait && limits.poll == base.poll)
        #expect(limits.memory == base.memory && limits.settle == base.settle)
        #expect(limits.sharesOpenRange && !base.sharesOpenRange)
        #expect(limits.requests == VisualShare.mostPictures)
        #expect(limits.requestWindow == base.requestWindow)
    }

    @Test func aBuildWithoutTheRelayStaysUnavailableAndRunsNothing() throws {
        let rig = Rig(fails: true)
        let service = try #require(rig.service)
        service.apply(enabled: true)
        #expect(service.state == .unavailable(VisualSharingUnavailable.notInThisBuild.description))
        service.sessionChanged(locked: true)
        #expect(rig.ends.closeAllCount == 0)
        service.apply(enabled: false)
        #expect(service.state == .off)
        let shipped = VisualSharingService(
            make: VisualSharingService.unbuilt,
            present: { _ in },
            dismiss: {}
        )
        shipped.apply(enabled: true)
        #expect(shipped.state == .unavailable(VisualSharingUnavailable.notInThisBuild.description))
    }

    @Test func lockEndsApprovalsAndConnectionsAndUnlockRestoresNothing() throws {
        let rig = Rig()
        let service = try #require(rig.service)
        service.apply(enabled: true)
        let isLocked = try #require(rig.isLocked)
        #expect(isLocked() == false)
        service.sessionChanged(locked: true)
        #expect(isLocked())
        #expect(rig.gate.revokeAllCount == 1)
        #expect(rig.ends.closeAllCount == 1)
        #expect(rig.dismissed == 1)
        service.sessionChanged(locked: false)
        #expect(isLocked() == false)
        rig.away.isAway = true
        #expect(isLocked())
        rig.away.isAway = false
        #expect(rig.made == 1)
        service.quit()
    }

    @Test func switchingOffOrQuittingStopsEverythingOnce() throws {
        let rig = Rig()
        let service = try #require(rig.service)
        service.apply(enabled: true)
        service.apply(enabled: false)
        #expect(service.state == .off)
        #expect(rig.gate.revokeAllCount == 1)
        #expect(rig.ends.stopCount == 1)
        service.quit()
        #expect(rig.ends.stopCount == 1)
        service.apply(enabled: true)
        #expect(rig.made == 2)
        service.quit()
        #expect(rig.ends.stopCount == 2)
    }

    @Test(.timeLimit(.minutes(1))) func requestsReachTheSheetOnlyWhileOn() async throws {
        let rig = Rig()
        let service = try #require(rig.service)
        func ask(_ frame: Int64) async {
            rig.gate.request(
                VisualPending(
                    attempt: UUID(),
                    recipient: VisualRecipient(
                        client: VisualClient(
                            kind: VisualClientKind.t3.rawValue,
                            launcher: VisualCodeIdentity(
                                team: "TEAMID1234",
                                identifier: "com.example.client"
                            )
                        ),
                        registration: UUID(),
                        session: UUID()
                    ),
                    ask: .instant(Date()),
                    display: nil,
                    candidates: [frame],
                    reviewUntil: Date().addingTimeInterval(120),
                    region: nil
                )
            )
            for _ in 0..<100 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(10))
        }
        service.apply(enabled: true)
        await ask(2)
        service.apply(enabled: false)
        await ask(3)
        #expect(rig.previewed == [2])
        service.apply(enabled: true)
        await ask(4)
        #expect(rig.previewed == [2, 4])
        service.quit()
    }

    @Test func theAssembledMakerRefusesBeforeOpeningAnythingWhileIncomplete() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-visual-maker-\(UUID().uuidString)")
        let noOrigin = VisualSharingService.assembled(
            dataDirectory: folder,
            recall: folder,
            queries: { nil },
            origin: nil,
            relayShipped: true,
            sessionsChanged: {},
            endSession: { _ in }
        )
        #expect(throws: VisualSharingUnavailable.notInThisBuild) {
            try noOrigin({ false }, { _ in })
        }
        let notOpen = VisualSharingService.assembled(
            dataDirectory: folder,
            recall: folder,
            queries: { nil },
            origin: VisualUnprovenOrigin(),
            relayShipped: true,
            sessionsChanged: {},
            endSession: { _ in }
        )
        #expect(throws: VisualSharingUnavailable.stillOpening) {
            try notOpen({ false }, { _ in })
        }
        let noRelay = VisualSharingService.assembled(
            dataDirectory: folder,
            recall: folder,
            queries: { nil },
            origin: VisualUnprovenOrigin(),
            relayShipped: false,
            sessionsChanged: {},
            endSession: { _ in }
        )
        #expect(throws: VisualSharingUnavailable.notInThisBuild) {
            try noRelay({ false }, { _ in })
        }
        #expect(FileManager.default.fileExists(atPath: folder.path) == false)
    }

    @Test func theSwitchLooksOnOnlyWhenSharingRuns() {
        func toggle(_ shown: VisualSharingState, offered: Bool = true) -> (
            checked: Bool, lines: [String], listed: Bool
        ) {
            var state = MenuState()
            state.screenImagesOffered = offered
            state.screenImages = shown
            let entries = SettingsSection.aiApps.entries(for: state)
            let checked = entries.contains {
                if case .button(let button) = $0 {
                    return button.action == .toggleScreenImages && button.isChecked
                }
                return false
            }
            let listed = entries.contains {
                if case .button(let button) = $0 {
                    return button.action == .toggleScreenImages
                }
                return false
            }
            let lines = entries.compactMap { entry -> String? in
                if case .info(let text) = entry { return text }
                return nil
            }
            return (checked, lines, listed)
        }
        let reason = VisualSharingUnavailable.notInThisBuild.description
        #expect(toggle(.off, offered: false).listed == false)
        #expect(toggle(.on, offered: false).listed == false)
        #expect(toggle(.unavailable(reason), offered: false).lines.contains(reason) == false)
        #expect(toggle(.off).listed)
        #expect(toggle(.off).checked == false)
        #expect(toggle(.unavailable(reason)).checked == false)
        #expect(toggle(.unavailable(reason)).lines.contains(reason))
        #expect(toggle(.on).checked)
        #expect(toggle(.on).lines.contains(reason) == false)
    }

    @Test func theSwitchStoresOnOnlyWhenSharingActuallyRuns() throws {
        struct Unsaved: Error {}
        let broken = Rig(fails: true)
        let refused = try #require(broken.service)
        var saved: [Bool] = []
        refused.switchTo(true) { saved.append($0) }
        #expect(saved.isEmpty)
        #expect(refused.state == .unavailable(VisualSharingUnavailable.notInThisBuild.description))

        let rig = Rig()
        let service = try #require(rig.service)
        saved = []
        service.switchTo(true) { saved.append($0) }
        #expect(saved == [true])
        #expect(service.state == .on)
        service.switchTo(false) { saved.append($0) }
        #expect(saved == [true, false])
        #expect(service.state == .off)
        #expect(rig.ends.stopCount == 1)

        service.switchTo(true) { _ in throw Unsaved() }
        #expect(service.state == .unavailable(VisualSharingUnavailable.notSaved.description))
        #expect(rig.ends.stopCount == 2)
        #expect(rig.gate.revokeAllCount >= 2)
    }

    @Test func endingOneSessionClosesOnlyThatConnection() throws {
        let rig = Rig()
        let service = try #require(rig.service)
        let session = UUID()
        service.endSession(session)
        #expect(rig.ends.closed.isEmpty)
        #expect(rig.gate.sessionRevokes.isEmpty)
        service.apply(enabled: true)
        service.endSession(session)
        #expect(rig.ends.closed == [session])
        #expect(rig.gate.sessionRevokes == [session])
        service.quit()
    }
}
