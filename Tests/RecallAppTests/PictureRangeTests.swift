import Foundation
import RecallKit
import Testing
import os

@testable import RecallApp
@testable import RecallServer

private let host = VisualCodeIdentity(team: "ABCDE12345", identifier: "com.example.host")
private let otherHost = VisualCodeIdentity(team: "ABCDE12345", identifier: "com.example.other")

private func app(_ kind: VisualClientKind, _ launcher: VisualCodeIdentity = host) throws
    -> PictureRangeApp
{
    try #require(PictureRangeApp(kind: kind, launcher: launcher))
}

@MainActor
private final class Rig {
    let id = UUID()
    let registration = UUID()
    var isRunning = true
    var registered: [VisualClientKind] = [.claudeCode]
    var launchers = [host]
    private(set) var saved: [ClosedRange<Date>] = []
    var whileSaving: () -> Void = {}
    var switchedOnAt: Date? = .distantPast
    var time = Date(timeIntervalSince1970: 1_800_000_000)
    var answers = true
    private(set) var endedQuestions = 0
    var count = 3
    var savedEveryWindow = false
    var whileAsking: () -> Void = {}
    private(set) var asked: [ClosedRange<Date>] = []
    private(set) var reasons: [String] = []
    private(set) var opened: [VisualShare] = []
    private(set) var closed = 0

    lazy var range = PictureRange(
        source: { [unowned self] in isRunning ? source : nil },
        switchedOnAt: { [unowned self] in switchedOnAt },
        prepare: { [unowned self] in
            #expect(asked.count == saved.count)
            saved.append($0)
            whileSaving()
        },
        confirm: { [unowned self] reason in
            reasons.append(reason)
            whileAsking()
            return answers
        },
        displayName: { _ in "Studio Display" },
        display: { 7 },
        endQuestion: { [unowned self] in endedQuestions += 1 },
        now: { [unowned self] in time }
    )

    private var source: PictureRangeSource {
        PictureRangeSource(
            id: id,
            startedAt: time.addingTimeInterval(-60),
            registration: { [unowned self] in registered.contains($0) ? registration : nil },
            launchers: { [unowned self] in $0 == registration ? launchers : [] },
            choose: { [weak self] since, until, display in
                display == 7 ? await self?.choose(since, until) ?? nil : nil
            },
            savedEveryWindow: { [weak self] _, _ in await self?.savedEveryWindow ?? false },
            open: { [unowned self] in
                opened.append($0)
                return true
            },
            close: { [unowned self] in closed += 1 },
            status: { [unowned self] in
                opened.last.map {
                    VisualShareStatus(share: $0, closesAt: time.addingTimeInterval(600))
                }
            },
            sent: { [] }
        )
    }

    private func choose(_ since: Date, _ until: Date) -> VisualShareChoice? {
        asked.append(since...until)
        guard count > 0 else { return nil }
        return VisualShareChoice(
            since: since,
            until: until,
            displayID: 1,
            pictures: (0..<count).map {
                VisualSharePicture(
                    frameID: Int64($0),
                    capturedAt: since.addingTimeInterval(Double($0))
                )
            }
        )
    }
}

@MainActor
struct PictureRangeTests {
    @Test func oneConfirmationOpensTheLastTenMinutesForOneApp() async throws {
        let rig = Rig()
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.asked == [rig.time.addingTimeInterval(-600)...rig.time])
        let reason = try #require(rig.reasons.first)
        #expect(rig.reasons.count == 1)
        #expect(reason.contains("3 pictures of your whole screen (Studio Display)"))
        #expect(
            reason.hasSuffix(
                "with every Claude Code session from com.example.host (ABCDE12345) "
                    + "and the company behind it"
            )
        )
        #expect(rig.saved == rig.asked)
        #expect(rig.opened.map(\.launcher) == [host])
        #expect(reason.contains(PictureRange.time(rig.time)))
        #expect(rig.opened.map(\.registration) == [rig.registration])
        #expect(rig.range.state.open?.pictures == 3)
        #expect(rig.range.state.note == nil && !rig.range.state.isAsking)
    }

    @Test func stoppingDuringTheSaveAsksNobody() async throws {
        let rig = Rig()
        rig.whileSaving = { rig.range.stop() }
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.saved.count == 1 && rig.asked.isEmpty && rig.reasons.isEmpty)
        #expect(rig.opened.isEmpty && !rig.range.state.isAsking)
        #expect(rig.endedQuestions == 1)
        rig.range.stop()
        #expect(rig.endedQuestions == 1)
    }

    @Test func onlyConnectedAppsAreOffered() throws {
        let rig = Rig()
        #expect(rig.range.state.apps == [try app(.claudeCode)])
        rig.launchers = [host, otherHost]
        #expect(
            rig.range.state.apps == [try app(.claudeCode), try app(.claudeCode, otherHost)]
        )
        rig.launchers = []
        #expect(rig.range.state.isSetUp && rig.range.state.apps.isEmpty)
        rig.registered = []
        #expect(!rig.range.state.isSetUp)
        #expect(
            PictureRangeApp(kind: .codex, launcher: .init(team: "x", identifier: "bad name"))
                == nil
        )
    }

    @Test func savingWaitsForItsWorkButNotForever() async {
        let quick = Task<Void, Never> {}
        await PictureRange.finished([quick], within: .seconds(3_600))
        let stuck = Task<Void, Never> { try? await Task.sleep(for: .seconds(3_600)) }
        await PictureRange.finished([quick, stuck], within: .milliseconds(100))
        #expect(!stuck.isCancelled)
        stuck.cancel()
    }

    @Test func waitingForWordsEndsWithTheFirstNewOne() async {
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let began = ContinuousClock.now
        await PictureRange.wordsArrive(within: .seconds(3_600)) {
            let look = looks.withLock { count in
                count += 1
                return count
            }
            return look < 3 ? nil : Date(timeIntervalSince1970: 1_800_000_000)
        }
        #expect(looks.withLock { $0 } == 3)
        #expect(ContinuousClock.now - began < .seconds(3_600))
    }

    @Test func aNoOpensNothing() async throws {
        let rig = Rig()
        rig.answers = false
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.opened.isEmpty)
        #expect(rig.range.state.note == PictureRange.stopped)
    }

    @Test func nothingFromBeforeTheSwitchWasOn() async throws {
        let rig = Rig()
        rig.switchedOnAt = rig.time.addingTimeInterval(-90)
        await rig.range.share(with: try app(.claudeCode))
        rig.switchedOnAt = nil
        await rig.range.share(with: try app(.claudeCode))
        #expect(
            rig.asked.map { $0.upperBound.timeIntervalSince($0.lowerBound) } == [90, 60]
        )
        rig.switchedOnAt = rig.time.addingTimeInterval(30)
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.asked.count == 2 && rig.opened.count == 2)
        #expect(rig.range.state.note == PictureRange.nothing)
    }

    @Test func theMenuSaysWhenEveryWindowWasRecorded() async throws {
        let rig = Rig()
        rig.count = 0
        rig.savedEveryWindow = true
        await rig.range.share(with: try app(.claudeCode))
        let (since, until) = (rig.time.addingTimeInterval(-600), rig.time)
        let said = PictureRange.everyWindow(from: since, to: until)
        #expect(rig.range.state.note == said)
        #expect(
            said == "No pictures to share from \(PictureRange.time(since)) to "
                + "\(PictureRange.time(until)). “Record private windows too” was on, "
                + "and AI apps get no pictures from that."
        )
        #expect(rig.reasons.isEmpty && rig.opened.isEmpty)
        rig.time.addTimeInterval(599)
        #expect(rig.range.state.note == said)
        rig.time.addTimeInterval(1)
        #expect(rig.range.state.note == nil)
        rig.count = 3
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.range.state.note == nil && rig.opened.count == 1)
    }

    @Test func withoutPicturesNobodyIsAsked() async throws {
        let rig = Rig()
        rig.count = 0
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.reasons.isEmpty && rig.opened.isEmpty)
        #expect(rig.range.state.note == PictureRange.nothing)
        await rig.range.share(with: try app(.codex))
        #expect(rig.asked.count == 1)
    }

    @Test(arguments: ["late", "clock back", "removed", "switched off", "stopped"])
    func aYesThatNoLongerFitsOpensNothing(_ change: String) async throws {
        let rig = Rig()
        rig.whileAsking = {
            switch change {
            case "late": rig.time += PictureRange.longestAnswer + 1
            case "clock back": rig.time -= 5
            case "removed": rig.registered = []
            case "switched off": rig.isRunning = false
            default: rig.range.stop()
            }
        }
        await rig.range.share(with: try app(.claudeCode))
        #expect(rig.reasons.count == 1)
        #expect(rig.opened.isEmpty)
        #expect(!rig.range.state.isAsking)
    }

    @Test func theMenuNamesTheOpenRangeAndHowToStopIt() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func titles(_ range: PictureRangeState) -> [String] {
            MenuModel.pictureEntries(for: range).map {
                switch $0 {
                case .info(let text): text
                case .button(let button): button.title
                case .submenu(let title, let entries): "\(title) [\(entries.count)]"
                case .separator: "-"
                }
            }
        }
        #expect(titles(PictureRangeState()).isEmpty)
        var range = PictureRangeState(isOn: true)
        #expect(titles(range) == ["Set Up Pictures for AI Apps…"])
        range.isSetUp = true
        #expect(titles(range) == [MenuModel.startAppFirst])
        range.apps = [try app(.claudeCode), try app(.codex)]
        #expect(titles(range) == [MenuModel.shareTitle + " [2]"])
        range.isAsking = true
        #expect(titles(range).last == "Don’t Share Pictures")
        range.isAsking = false
        range.open = PictureRangeState.Open(
            app: "Codex",
            pictures: 4,
            since: now.addingTimeInterval(-600),
            until: now,
            closesAt: now.addingTimeInterval(-600)
        )
        #expect(titles(range).first?.hasPrefix("Codex can get 4 pictures, ") == true)
        #expect(titles(range).last == "Stop Sharing Pictures")
        range.sent = [
            VisualSentPicture(
                share: UUID(),
                frameID: 1,
                kind: "codex",
                capturedAt: now,
                sentAt: now
            )
        ]
        #expect(titles(range).last == "1 Picture Sent to AI Apps [1]")
        range.open = nil
        #expect(
            titles(range) == [
                MenuModel.shareTitle + " [2]", "1 Picture Sent to AI Apps [1]",
            ]
        )
        #expect(MenuAction.stopSharingPictures.worksBehindMessage)
        #expect(!MenuAction.sharePictures(try app(.codex)).worksBehindMessage)
    }
}
