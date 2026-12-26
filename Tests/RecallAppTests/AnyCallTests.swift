import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallApp

private let chrome = CallSource(
    pid: 10,
    bundleID: "com.google.Chrome",
    name: "Google Chrome",
    isBrowser: true
)
private let slack = CallSource(pid: 20, bundleID: "com.example.chat", name: "Example Chat")

struct AnyCallTrackerTests {
    private final class Line {
        var tracker = AnyCallTracker()
        let origin = ContinuousClock.Instant.now
        var second = 0.0

        @discardableResult
        func see(
            _ users: [CallSoundUser]?,
            connected: Set<Int32> = [],
            every step: Double = 1,
            isKnownCall: Bool = false,
            refused: [MeetingEndpoint] = [],
            knownAppListens: Bool = false,
            claimed: CallSource? = nil,
            room: Int? = nil,
            accepted: MeetingEndpoint? = nil,
            interrupted: MeetingEndpoint? = nil,
            holding: MeetingEndpoint? = nil,
            unread: MeetingDoubt = .soundList,
            leftOut: CallSource? = nil,
            for seconds: Int = 1
        ) -> MeetingSignal {
            var answer = MeetingSignal.none
            for _ in 0..<seconds {
                second += step
                answer = tracker.check(
                    users,
                    connected: connected,
                    isKnownCall: isKnownCall,
                    knownAppListens: knownAppListens,
                    claimed: claimed,
                    room: room,
                    accepted: accepted,
                    refused: refused,
                    interrupted: interrupted,
                    holding: holding,
                    unread: unread,
                    mayAsk: { $0 != leftOut },
                    now: origin.advanced(by: .seconds(second))
                )
            }
            return answer
        }
    }

    private func user(_ source: CallSource, _ input: Bool, _ output: Bool) -> [CallSoundUser] {
        [CallSoundUser(source: source, input: input, output: output)]
    }

    private func call(_ signal: MeetingSignal) -> MeetingEndpoint? {
        guard case .confirmed(let endpoint) = signal else { return nil }
        return endpoint
    }

    @Test(arguments: [chrome, slack])
    func microphoneAndSoundForFiveSecondsIsACall(_ source: CallSource) {
        let line = Line()
        #expect(line.see(user(source, true, true), for: 5) == .none)
        let found = call(line.see(user(source, true, true)))
        #expect(found?.source == source)
        #expect(found?.app == .other)
        #expect(call(line.see(user(source, true, true), for: 600)) == found)
    }

    @Test func oneOfTheTwoAloneIsNoCall() {
        for (input, output) in [(true, false), (false, true), (false, false)] {
            #expect(Line().see(user(chrome, input, output), for: 120) == .none)
        }
    }

    @Test func twoProcessesOfOneAppCountTogether() {
        let line = Line()
        let both = user(chrome, true, false) + user(chrome, false, true)
        #expect(call(line.see(both, for: 6))?.source == chrome)
    }

    @Test func microphoneInOneAppAndSoundInAnotherIsNoCall() {
        let line = Line()
        #expect(line.see(user(chrome, true, false) + user(slack, false, true), for: 60) == .none)
    }

    @Test func aShortSoundBesideDictationIsNoCall() {
        let line = Line()
        for _ in 0..<10 {
            #expect(line.see(user(chrome, true, true), for: 2) == .none)
            #expect(line.see(user(chrome, true, false), for: 5) == .none)
        }
    }

    @Test func mutingAndUnmutingStaysTheSameCallWhileConnected() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(found != nil)
        #expect(call(line.see(user(chrome, false, true), connected: [10], for: 118)) == found)
        #expect(call(line.see(user(chrome, true, true), connected: [10])) == found)
    }

    @Test func aLostConnectionEndsTheCallWhileAVideoPlays() {
        let line = Line()
        line.see(user(chrome, true, true), connected: [10], for: 20)
        #expect(line.see(user(chrome, false, true), for: 2) == .none)
        #expect(line.see(user(chrome, false, true), for: 60) == .none)
    }

    @Test func aShortConnectionLossWithAnOpenMicrophoneKeepsTheCall() {
        let line = Line()
        let users = user(chrome, true, true)
        let found = call(line.see(users, connected: [10], for: 6))
        #expect(found != nil)
        for _ in 0..<5 {
            #expect(call(line.see(users, for: 4)) == found)
            #expect(call(line.see(users, connected: [10])) == found)
        }
    }

    @Test func withoutAConnectionSignMutingLastsTwoMinutes() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(call(line.see(user(slack, false, true), for: 119)) == found)
        #expect(line.see(user(slack, false, true)) == .none)
    }

    @Test func anAppThatStopsBothEndsTheCallAfterAShortGap() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(call(line.see([], for: 4)) == found)
        #expect(call(line.see(user(slack, true, true))) == found)
        #expect(line.see([], for: 5) == .none)
    }

    @Test func aMicrophoneThatStaysOpenAfterTheCallIsNotANewCall() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 10))
        #expect(call(line.see(user(chrome, true, true), for: 4)) == found)
        #expect(line.see(user(chrome, true, true)) == .none)
        #expect(line.see(user(chrome, true, true), for: 60) == .none)
        let next = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(next != nil && next != found)
        #expect(line.see(user(chrome, true, true), for: 5) == .none)
        line.see([], for: 1)
        #expect(call(line.see(user(chrome, true, true), for: 6)) != nil)
    }

    @Test func joiningAgainIsAnotherCall() {
        let line = Line()
        let first = call(line.see(user(slack, true, true), for: 6))
        line.see([], for: 11)
        let second = call(line.see(user(slack, true, true), for: 6))
        #expect(first != nil && second != nil && first != second)
    }

    @Test func aSecondAppDoesNotTakeOverARunningCall() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), for: 6))
        let both = user(chrome, true, true) + user(slack, true, true)
        #expect(call(line.see(both, for: 60)) == found)
    }

    @Test func aSkippedCallHidesNoOtherAppAndIsNotAskedAboutAgain() throws {
        let line = Line()
        let first = try #require(call(line.see(user(chrome, true, true), for: 6)))
        #expect(line.see(user(chrome, true, true), refused: [first]) == .none)
        #expect(line.see(user(chrome, true, true), for: 60) == .none)
        let both = user(chrome, true, true) + user(slack, true, true)
        let second = try #require(call(line.see(both, for: 6)))
        #expect(second.source == slack)
        #expect(call(line.see(both, for: 60)) == second)
        line.see(user(slack, true, true), for: 6)
        line.see([], for: 11)
        #expect(call(line.see(user(chrome, true, true), for: 6))?.source == chrome)
    }

    @Test func aKnownCallIsNotInterrupted() {
        let line = Line()
        #expect(line.see(user(chrome, true, true), isKnownCall: true, for: 60) == .none)
        #expect(call(line.see(user(chrome, true, true))) != nil)
    }

    @Test func aMomentWithoutAnAnswerKeepsTheCallButNotForLong() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(call(line.see(nil, for: 4)) == found)
        #expect(call(line.see(user(slack, true, true))) == found)
        #expect(line.see(nil, for: 5) == .uncertain)
        #expect(Line().see(nil, for: 60) == .uncertain)
    }

    @Test func aBrowserThatCannotBeCheckedTwiceIsAskedAboutAgain() {
        let line = Line()
        let users = user(chrome, true, true)
        let found = call(line.see(users, connected: [10], for: 6))
        #expect(found != nil)
        #expect(call(line.see(nil)) == found)
        #expect(call(line.see(users, connected: [10])) == found)
        #expect(line.see(nil, holding: found) == .uncertain)
        #expect(line.tracker.doubt == .soundList)
        #expect(line.see(nil, every: 0.94, holding: found) == .uncertain)
        #expect(line.tracker.doubt == .unchecked)
        #expect(line.see(users, connected: [10], for: 5) == .none)
        let next = call(line.see(users, connected: [10]))
        #expect(next != nil && next != found)
    }

    @Test(arguments: [MeetingDoubt.soundList, .powerList, .settings])
    func aCallWithSoundIsOnlyHeldWhileNothingCanBeRead(_ doubt: MeetingDoubt) {
        for source in [chrome, slack] {
            let line = Line()
            let users = user(source, true, true)
            let found = call(line.see(users, for: 6))
            #expect(line.see(nil, holding: found, unread: doubt) == .uncertain)
            #expect(line.tracker.doubt == doubt)
            #expect(doubt.mayPass == (doubt != .settings))
            #expect(call(line.see(users, holding: found)) == found)
            #expect(line.tracker.doubt == nil)
        }
    }

    @Test func oneSlowFailedCheckDoesNotEndABrowserCall() {
        let line = Line()
        let users = user(chrome, true, true)
        let found = call(line.see(users, connected: [10], for: 6))
        #expect(line.see(nil, every: 2.1, holding: found) == .uncertain)
        #expect(line.tracker.doubt == .soundList)
        #expect(call(line.see(users, connected: [10], holding: found)) == found)
    }

    @Test func aMutedCallEndsWhenItsConnectionWasNotSeenTwice() {
        for lostFirst in [true, false] {
            let line = Line()
            let muted = user(chrome, false, true)
            line.see(user(chrome, true, true), connected: [10], for: 6)
            let found = call(line.see(muted, connected: [10]))
            #expect(found != nil)
            #expect(line.see(lostFirst ? muted : nil, holding: found) == .uncertain)
            let second = line.see(lostFirst ? nil : muted, holding: found)
            #expect(second == (lostFirst ? .uncertain : .none))
            #expect(!lostFirst || line.tracker.doubt == .unchecked)
            #expect(call(line.see(muted, connected: [10])) == nil)
        }
    }

    @Test func aHeldCallIsNotConfirmedWhileItsAppIsQuiet() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(line.see(nil, holding: found, for: 3) == .uncertain)
        #expect(line.see([], holding: found) == .uncertain)
        #expect(line.tracker.doubt == .quiet)
        #expect(line.see([], holding: found) == .none)
    }

    @Test func aBreakWhileMutedDoesNotMakeTheCallLonger() {
        let line = Line()
        let muted = user(chrome, false, true)
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(call(line.see(muted, connected: [10], for: 1_000)) == found)
        #expect(call(line.see([], connected: [10], for: 6)) == found)
        #expect(call(line.see(muted, connected: [10], for: 793)) == found)
        #expect(line.see(muted, connected: [10]) == .none)
    }

    @Test(arguments: [true, false])
    func aCallWithSoundIsOnlyHeldWhileItsConnectionIsGone(listens: Bool) {
        let line = Line()
        let users = user(chrome, listens, true)
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(line.see(users, holding: found) == .uncertain)
        #expect(line.tracker.doubt == .connection)
        #expect(call(line.see(users, connected: [10], holding: found)) == found)
        #expect(line.see(users, holding: found, for: listens ? 4 : 1) == .uncertain)
        #expect(line.see(users, holding: found) == .none)
    }

    @Test func afterALockAnOpenCallIsAskedAboutAgainButASkippedOneIsNot() throws {
        let line = Line()
        let found = try #require(call(line.see(user(chrome, true, true), for: 6)))
        line.second += 300
        #expect(line.see(user(chrome, true, true), for: 5) == .none)
        let again = try #require(call(line.see(user(chrome, true, true))))
        #expect(again != found)
        #expect(line.see(user(chrome, true, true), refused: [again]) == .none)
        line.second += 300
        #expect(line.see(user(chrome, true, true), for: 60) == .none)
        line.second += 700
        #expect(call(line.see(user(chrome, true, true), for: 7)) != nil)
    }

    @Test func unmutingLateInAnUnbrokenCallAsksNothing() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        for _ in 0..<5 {
            #expect(call(line.see(user(chrome, false, true), connected: [10], for: 900)) == found)
            #expect(call(line.see(user(chrome, true, true), connected: [10], for: 5)) == found)
        }
    }

    @Test func aMicrophoneThatComesBackAfterLongAndABreakNeedsANewAnswer() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(call(line.see(user(chrome, false, true), connected: [10], for: 100)) == found)
        #expect(call(line.see([], connected: [10], for: 6)) == found)
        #expect(call(line.see(user(chrome, false, true), connected: [10], for: 100)) == found)
        #expect(line.see(user(chrome, true, true), connected: [10]) == .none)
        let next = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(next != nil && next != found)
    }

    @Test func aShortLockAsksAgainAndASkipJustBeforeItIsKept() throws {
        let line = Line()
        let found = try #require(call(line.see(user(chrome, true, true), for: 6)))
        line.second += 3
        #expect(line.see(user(chrome, true, true), interrupted: found) == .none)
        let next = try #require(call(line.see(user(chrome, true, true), for: 5)))
        #expect(next != found)
        line.second += 60
        #expect(line.see(user(chrome, true, true), refused: [next], for: 60) == .none)
    }

    @Test func aKnownAppWithTheMicrophoneNeverMakesTheQuestionFlash() {
        let line = Line()
        for _ in 0..<60 {
            let seen = line.see(user(chrome, false, true), connected: [10], knownAppListens: true)
            #expect(seen == .none)
        }
        #expect(call(line.see(user(chrome, true, true), knownAppListens: true, for: 6)) != nil)
    }

    @Test func aShortConnectionLossDoesNotBringASkippedCallBack() throws {
        let line = Line()
        let users = user(chrome, true, true)
        let found = try #require(call(line.see(users, connected: [10], for: 6)))
        line.see(users, connected: [10], refused: [found])
        #expect(line.see(users, for: 9) == .none)
        #expect(line.see(users, connected: [10], for: 60) == .none)
    }

    @Test func aSkippedCallDoesNotBlockTheBrowserForever() throws {
        let line = Line()
        let users = user(chrome, true, true)
        let found = try #require(call(line.see(users, connected: [10], for: 6)))
        line.see(users, connected: [10], refused: [found])
        #expect(line.see([], connected: [10], for: 600) == .none)
        #expect(call(line.see(users, connected: [10], for: 6)) != nil)
    }

    @Test func aNewCallSoonAfterASkippedOneIsAskedAbout() throws {
        let line = Line()
        let users = user(chrome, true, true)
        let found = try #require(call(line.see(users, connected: [10], for: 6)))
        line.see(users, connected: [10], refused: [found])
        line.see([], for: 10)
        #expect(call(line.see(users, connected: [10], for: 6)) != nil)
    }

    @Test func anOldSkipDoesNotCountForALaterGoogleMeetCall() throws {
        let line = Line()
        let users = user(chrome, true, true)
        let found = try #require(call(line.see(users, for: 6)))
        line.see(users, refused: [found], for: 480)
        #expect(line.see(users, isKnownCall: true, claimed: chrome, room: 3) == .none)
        #expect(!line.tracker.wasSkipped(10))
        let same = Line()
        let first = try #require(call(same.see(users, for: 6)))
        same.see(users, isKnownCall: true, refused: [first], claimed: chrome, room: 3, for: 300)
        #expect(same.tracker.wasSkipped(10))
        same.see(users, isKnownCall: true, claimed: chrome, room: 4)
        #expect(!same.tracker.wasSkipped(10))
    }

    @Test func aSkippedGoogleMeetCallsOwnOfferIsHeldBack() {
        let meet = MeetingEndpoint(app: .meet, pid: 10, call: 3)
        let signal = MeetingSignal.confirmed(meet)
        #expect(AnyCall.afterSkip(true, signal, accepted: nil) == .none)
        #expect(AnyCall.afterSkip(true, signal, accepted: meet) == signal)
        #expect(AnyCall.afterSkip(false, signal, accepted: nil) == signal)
    }

    @Test func anAppLeftOutDuringItsCallEndsAtOnce() {
        let line = Line()
        #expect(call(line.see(user(chrome, true, true), connected: [10], for: 6)) != nil)
        #expect(line.see([], connected: [10], leftOut: chrome) == .none)
    }

    @Test func aSkipCountsForTheGoogleMeetCallBehindIt() throws {
        let line = Line()
        let users = user(chrome, true, true)
        let found = try #require(call(line.see(users, for: 6)))
        line.see(users, refused: [found], claimed: chrome)
        #expect(line.tracker.wasSkipped(10))
        let other = Line()
        let open = try #require(call(other.see(users, for: 6)))
        #expect(other.see(users, claimed: chrome) == .none)
        #expect(!other.tracker.wasSkipped(10))
        #expect(other.see(users, for: 60) == .none)
        let accepted = Line()
        #expect(call(accepted.see(users, for: 6)) == open)
        #expect(call(accepted.see(users, claimed: chrome, accepted: open)) == open)
    }

    @Test func anotherTabsConnectionDoesNotKeepACallForever() {
        let line = Line()
        let found = call(line.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(call(line.see(user(chrome, false, true), connected: [10], for: 1799)) == found)
        #expect(line.see(user(chrome, false, true), connected: [10]) == .none)
        let quiet = Line()
        let other = call(quiet.see(user(chrome, true, true), connected: [10], for: 6))
        #expect(call(quiet.see([], connected: [10], for: 1799)) == other)
        #expect(quiet.see([], connected: [10]) == .none)
    }

    @Test func aKnownAppThatTakesTheMicrophoneEndsAnAbandonedCall() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(call(line.see(user(slack, true, true), knownAppListens: true, for: 60)) == found)
        #expect(line.see(user(slack, false, true), knownAppListens: true) == .none)
    }

    @Test func aGoogleMeetCallWithItsOwnOfferIsNotAskedAboutTwice() {
        let line = Line()
        line.see(user(chrome, true, true), isKnownCall: true, claimed: chrome, for: 30)
        #expect(line.see(user(chrome, true, true), for: 60) == .none)
        line.see([], for: 6)
        #expect(call(line.see(user(chrome, true, true), for: 6)) != nil)
    }

    @Test func aSkippedCallStaysSkippedThroughMuting() throws {
        let line = Line()
        let found = try #require(call(line.see(user(slack, true, true), for: 6)))
        line.see(user(slack, true, true), refused: [found])
        line.see(user(slack, false, true), for: 599)
        #expect(line.see(user(slack, true, true), for: 60) == .none)
    }

    @Test func aLiveConnectionNeedsOnlyOneOfTheTwo() {
        for (input, output, isCall) in [
            (true, false, true), (false, true, true), (false, false, false),
        ] {
            let line = Line()
            let users = user(chrome, input, output)
            #expect((call(line.see(users, connected: [10], for: 6)) != nil) == isCall)
        }
    }

    @Test func aCallThatWasSilentForLongCanStartAgain() {
        let line = Line()
        let found = call(line.see(user(slack, true, true), for: 6))
        #expect(call(line.see(user(slack, true, false), for: 299)) == found)
        #expect(line.see(user(slack, true, false)) == .none)
        let next = call(line.see(user(slack, true, true), for: 6))
        #expect(next != nil && next != found)
    }
}

struct AnyCallOwnerTests {
    private let apps = [
        AnyCall.Running(
            pid: 10,
            bundleID: "com.google.Chrome",
            name: "Google Chrome",
            path: "/Applications/Google Chrome.app"
        ),
        AnyCall.Running(
            pid: 20,
            bundleID: "com.example.chat",
            name: "Example Chat",
            path: "/Applications/Example Chat.app"
        ),
        AnyCall.Running(
            pid: 30,
            bundleID: "com.apple.Safari",
            name: "Safari",
            path: "/System/Applications/Safari.app"
        ),
    ]

    private func owner(
        _ pid: Int32,
        _ bundle: String?,
        _ path: String,
        among apps: [AnyCall.Running]? = nil,
        parents: [Int32: Int32] = [:],
        responsible: [Int32: Int32] = [:]
    ) -> Int32? {
        AnyCall.owner(
            of: pid,
            bundle: bundle,
            path: path,
            among: apps ?? self.apps,
            parent: { parents[$0] },
            responsible: { responsible[$0] }
        )?.pid
    }

    @Test func aHelperBelongsToTheAppAroundIt() {
        let helper =
            "/Applications/Google Chrome.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper"
        #expect(owner(11, "com.google.Chrome.helper", helper) == 10)
        #expect(owner(10, "com.google.Chrome", "/Applications/Google Chrome.app/x") == 10)
    }

    @Test func aWebKitProcessBelongsToTheAppMacOSNames() {
        let kit = "com.apple.WebKit.GPU"
        #expect(owner(31, kit, "/System/GPU", responsible: [31: 30]) == 30)
        #expect(owner(31, kit, "/System/GPU", responsible: [31: 20]) == 20)
        #expect(owner(31, kit, "/System/GPU", responsible: [31: 99]) == nil)
        #expect(owner(31, kit, "/System/GPU") == nil)
    }

    @Test func aProgramOutsideEveryAppIsLeftOut() {
        #expect(owner(9, "com.apple.replayd", "/usr/libexec/replayd") == nil)
        #expect(owner(9, "com.example", "/Applications/Google Chrome.app.other/x") == nil)
        #expect(owner(9, nil, "/usr/local/bin/tool") == nil)
    }

    @Test func twoCopiesOfOneAppNeedTheRightParent() {
        let second = AnyCall.Running(
            pid: 12,
            bundleID: "com.google.Chrome",
            name: "Google Chrome",
            path: "/Applications/Google Chrome.app"
        )
        let helper = "/Applications/Google Chrome.app/Contents/Helpers/Helper"
        #expect(owner(11, nil, helper, among: apps + [second]) == nil)
        #expect(owner(11, nil, helper, among: apps + [second], parents: [11: 13, 13: 12]) == 12)
    }

    @Test func onlyAnAcceptedCallComesBeforeAKnownOne() {
        let endpoint = MeetingEndpoint(app: .other, pid: 10, source: chrome)
        let any = MeetingSignal.confirmed(endpoint)
        let teams = MeetingEndpoint(app: .teams, pid: 42)
        func merged(
            _ answer: MeetingSignal,
            _ ordinary: MeetingSignal,
            accepted: MeetingEndpoint? = nil
        ) -> MeetingSignal {
            AnyCall.merged(answer, accepted: accepted, ordinary: ordinary)
        }
        for known in [MeetingSignal.confirmed(teams), .possible(teams)] {
            #expect(merged(any, known, accepted: endpoint) == any)
            #expect(merged(any, known) == known)
            #expect(merged(any, known, accepted: teams) == known)
            #expect(merged(.none, known) == known)
        }
        #expect(merged(any, .uncertain) == any)
        #expect(merged(any, .none) == any)
        #expect(merged(.none, .uncertain) == .uncertain)
        #expect(merged(.uncertain, .none) == .uncertain)
        #expect(merged(.none, .none) == .none)
        for known in [MeetingSignal.confirmed(teams), .possible(teams), .uncertain, .none] {
            #expect(merged(.none, known, accepted: endpoint) == .none)
            #expect(merged(.uncertain, known, accepted: endpoint) == .uncertain)
            #expect(merged(.uncertain, known, accepted: teams) == known)
            #expect(merged(any, known, accepted: teams) == known)
        }
    }

    @Test func theReasonComesFromWhoeverWatchesTheCall() {
        let other = MeetingEndpoint(app: .other, pid: 10, source: chrome)
        let teams = MeetingEndpoint(app: .teams, pid: 42)
        func reason(
            _ signal: MeetingSignal,
            _ accepted: MeetingEndpoint?,
            _ own: MeetingDoubt?,
            _ reader: MeetingDoubt?
        ) -> MeetingDoubt? {
            AnyCall.reason(for: signal, accepted: accepted, own: own, reader: reader)
        }
        #expect(reason(.uncertain, other, .connection, .severalCalls) == .connection)
        #expect(reason(.uncertain, other, .unchecked, .otherMicrophone) == .unchecked)
        #expect(reason(.uncertain, teams, .soundList, .severalCalls) == .severalCalls)
        #expect(reason(.uncertain, teams, .soundList, nil) == nil)
        #expect(reason(.uncertain, nil, .soundList, nil) == .soundList)
        #expect(reason(.none, other, .soundList, .otherMicrophone) == nil)
    }
}

@MainActor
struct AnyCallQuestionTests {
    @MainActor
    private final class Fixture {
        let origin = ContinuousClock.Instant.now
        let start = Date(timeIntervalSince1970: 10_000)
        var second = 0
        var withoutSound = false
        var microphone = true
        var sounds = [String]()
        var saved = [[String: String]]()
        lazy var controller = MeetingController(
            preferences: [.other: .ask],
            eligible: { true },
            micAvailable: { [unowned self] in microphone },
            micTurnedOff: { [unowned self] in !microphone },
            save: { _, _ in },
            anyCall: { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) },
            saveNeverAsk: { [unowned self] in saved.append($0) },
            addsSound: { [unowned self] _ in !withoutSound },
            leavesOutSound: { [unowned self] _ in withoutSound },
            renew: { [unowned self] endpoint, continuing in
                sounds.append("\(continuing ? "keep" : "start") \(endpoint.bundleID ?? "none")")
                return true
            },
            endAudio: {},
            now: { [unowned self] in start.addingTimeInterval(Double(second)) },
            clock: { [unowned self] in origin.advanced(by: .seconds(second)) },
            schedulesChecks: false
        )

        func see(_ signal: MeetingSignal, times: Int = 1) throws {
            for _ in 0..<times {
                second += 1
                let check = try #require(controller.beginCheck())
                controller.complete(check, signal: signal)
            }
        }
    }

    private let call = MeetingSignal.confirmed(
        MeetingEndpoint(app: .other, pid: 10, call: 1, source: chrome)
    )

    @Test func nothingIsRecordedBeforeTheClick() throws {
        let fixture = Fixture()
        try fixture.see(call, times: 20)
        let offer = try #require(fixture.controller.status.offer)
        #expect(offer.question == "Are you on a call?")
        #expect(offer.acceptTitle == "Record It")
        #expect(offer.explanation.contains("Google Chrome"))
        #expect(offer.explanation.contains("other tabs and private windows"))
        #expect(fixture.sounds.isEmpty)
        #expect(!fixture.controller.status.inCall)
    }

    @Test func oneClickRecordsUntilTheCallEnds() throws {
        let fixture = Fixture()
        try fixture.see(call)
        fixture.controller.respond(to: try #require(fixture.controller.status.offer), accept: true)
        try fixture.see(call, times: 30)
        #expect(fixture.sounds.first == "start com.google.Chrome")
        #expect(fixture.sounds.dropFirst().allSatisfy { $0 == "keep com.google.Chrome" })
        #expect(fixture.controller.status.caption?.hasPrefix("Google Chrome") == true)
        let count = fixture.sounds.count
        try fixture.see(.none, times: 3)
        #expect(fixture.sounds.count == count)
        #expect(!fixture.controller.status.inCall)
        #expect(fixture.controller.status.previous?.source == chrome)
    }

    @Test(arguments: [true, false])
    func oneCallIsAskedAboutOnce(skipped: Bool) throws {
        let fixture = Fixture()
        try fixture.see(call)
        let offer = try #require(fixture.controller.status.offer)
        if skipped { fixture.controller.respond(to: offer, accept: false) }
        if !skipped {
            try fixture.see(call, times: 59)
            #expect(fixture.controller.status.offer == offer)
        }
        try fixture.see(call, times: 2)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(call, times: 600)
        #expect(fixture.controller.status.offer == nil)
        #expect(fixture.sounds.isEmpty)
        let check = try #require(fixture.controller.beginCheck())
        #expect(check.refused.contains(offer.endpoint))
        #expect(check.accepted == nil)
        fixture.controller.complete(check, signal: call)
        try fixture.see(.none)
        try fixture.see(
            .confirmed(MeetingEndpoint(app: .other, pid: 10, call: 2, source: chrome))
        )
        #expect(fixture.controller.status.offer != nil)
    }

    @Test func aStoppedTeamsCallStaysStoppedThroughAGap() throws {
        let teams = MeetingEndpoint(app: .teams, pid: 42)
        var sounds = 0
        let controller = MeetingController(
            preferences: [.other: .ask, .teams: .always],
            eligible: { true },
            save: { _, _ in },
            anyCall: { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) },
            renew: { _, _ in
                sounds += 1
                return true
            },
            endAudio: {},
            schedulesChecks: false
        )
        func see(_ ordinary: MeetingSignal) throws {
            let check = try #require(controller.beginCheck())
            controller.complete(
                check,
                signal: AnyCall.merged(.none, accepted: check.accepted, ordinary: ordinary)
            )
        }
        try see(.confirmed(teams))
        #expect(sounds == 1)
        controller.stop(try #require(controller.status.episode))
        try see(.uncertain)
        try see(.confirmed(teams))
        #expect(sounds == 1)
        #expect(!controller.status.inCall)
    }

    @Test func aLockIsPassedOnOnceAndIsNoSkip() throws {
        let fixture = Fixture()
        try fixture.see(call)
        let offer = try #require(fixture.controller.status.offer)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(call)
        fixture.controller.suspend()
        fixture.second += 1
        let check = try #require(fixture.controller.beginCheck())
        #expect(check.interrupted == offer.endpoint)
        #expect(check.refused.isEmpty)
        fixture.controller.complete(check, signal: .none)
        fixture.second += 1
        #expect(fixture.controller.beginCheck()?.interrupted == nil)
    }

    @Test func aMicrophoneThatIsOffIsNamedInTheQuestion() throws {
        let fixture = Fixture()
        fixture.microphone = false
        try fixture.see(call)
        let offer = try #require(fixture.controller.status.offer)
        #expect(offer.explanation.contains("Your microphone is off in Recall"))
        #expect(!offer.explanation.contains("both sides"))
        fixture.microphone = true
        try fixture.see(call)
        let next = try #require(fixture.controller.status.offer)
        #expect(next.explanation.contains("both sides"))
        #expect(fixture.sounds.isEmpty)
    }

    @Test func switchedOffNothingIsReadShownOrStarted() async throws {
        let name = "test.example.any-call.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!AnyCall.isSwitchedOn(nil))
        #expect(!AnyCall.isSwitchedOn(defaults))
        let withoutDefaults = AppDelegate.anyCallCheck(in: nil) == nil
        #expect(withoutDefaults)
        let withoutSwitch = AppDelegate.anyCallCheck(in: defaults) == nil
        #expect(withoutSwitch)
        #expect(AppDelegate.meetingPreferences(in: defaults).isEmpty)
        defaults.set("ask", forKey: AppDelegate.meetingPreferencePrefix + "other")
        #expect(AppDelegate.meetingPreferences(in: defaults).isEmpty)
        for wanted in [[MeetingApp: MeetingPreference](), [.other: .ask]] {
            let controller = MeetingController(
                preferences: wanted,
                eligible: { true },
                save: { _, _ in },
                renew: { _, _ in true },
                endAudio: {}
            )
            controller.refresh()
            #expect(!controller.offersAnyCall)
            #expect(!controller.monitoring)
            #expect(!controller.configured)
            #expect(controller.beginCheck() == nil)
            #expect(controller.preferences[.other] == nil)
            #expect(controller.status == MeetingStatus())
            controller.shutdown()
        }
        #expect(
            defaults.persistentDomain(forName: name)?.keys.sorted() == [
                "meetingNotesPreference.other"
            ]
        )
    }

    @Test func turningTheSwitchOnCountsFromTheNextStart() throws {
        let name = "test.example.any-call.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("off", forKey: AppDelegate.meetingPreferencePrefix + "other")
        defaults.set("always", forKey: AppDelegate.meetingPreferencePrefix + "teams")
        let controller = MeetingController(
            preferences: AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true),
            eligible: { true },
            save: { _, _ in },
            anyCall: AppDelegate.anyCallCheck(in: defaults, isOffered: true),
            saveAnyCall: { AppDelegate.switchAnyCall($0, in: defaults) },
            renew: { _, _ in true },
            endAudio: {},
            schedulesChecks: false
        )
        #expect(!controller.asksAnyCallNextStart)
        controller.switchAnyCall(true)
        #expect(controller.asksAnyCallNextStart && !controller.offersAnyCall)
        #expect(controller.preferences == [.teams: .always])
        let next = MeetingController(
            preferences: AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true),
            eligible: { true },
            save: { _, _ in },
            anyCall: AppDelegate.anyCallCheck(in: defaults, isOffered: true),
            renew: { _, _ in true },
            endAudio: {},
            schedulesChecks: false
        )
        #expect(next.asksAnyCallNextStart && next.offersAnyCall)
        #expect(next.preferences == [.teams: .always, .other: .ask])
    }

    @Test(arguments: [MeetingApp.other, .meet, .teams])
    func turningTheSwitchOffCountsAtOnceAndStays(_ app: MeetingApp) throws {
        let name = "test.example.any-call.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for other in ["teams", "meet"] {
            defaults.set("ask", forKey: AppDelegate.meetingPreferencePrefix + other)
        }
        let before = AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true)
        AppDelegate.switchAnyCall(true, in: defaults)
        var second = 0.0
        let origin = ContinuousClock.Instant.now
        let controller = MeetingController(
            preferences: AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true),
            eligible: { true },
            save: { _, _ in },
            anyCall: AppDelegate.anyCallCheck(in: defaults, isOffered: true),
            saveAnyCall: { AppDelegate.switchAnyCall($0, in: defaults) },
            renew: { _, _ in true },
            endAudio: {},
            now: { Date(timeIntervalSince1970: 10_000 + second) },
            clock: { origin.advanced(by: .seconds(second)) },
            schedulesChecks: false
        )
        let source = app == .other ? chrome : nil
        let call = MeetingSignal.confirmed(MeetingEndpoint(app: app, pid: 10, source: source))
        func see(_ signal: MeetingSignal) throws {
            second += 1
            controller.complete(try #require(controller.beginCheck()), signal: signal)
        }
        try see(call)
        controller.respond(to: try #require(controller.status.offer), accept: true)
        try see(call)
        try see(call)
        #expect(controller.status.inCall)
        controller.switchAnyCall(false)
        #expect(controller.status.inCall == (app == .teams))
        #expect(!controller.offersAnyCall && !controller.asksAnyCallNextStart)
        #expect(controller.preferences == before)
        #expect((controller.status.previous == nil) == (app == .teams))
        try see(app == .teams ? call : .none)
        #expect(try #require(controller.beginCheck()).enabled == [.teams, .meet])
        #expect(AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true) == before)
        let isGone = AppDelegate.anyCallCheck(in: defaults, isOffered: true) == nil
        #expect(isGone)
    }

    @Test func turningTheSwitchOffKeepsTheEndOfACallThatWasOver() throws {
        var second = 0.0
        var events = [String]()
        let origin = ContinuousClock.Instant.now
        let controller = MeetingController(
            preferences: [.other: .ask],
            eligible: { true },
            save: { _, _ in },
            anyCall: { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) },
            renew: { _, _ in true },
            endAudio: { events.append("drop") },
            finishAudio: { _ in
                events.append("finish")
                return { events.append("withdraw") }
            },
            now: { Date(timeIntervalSince1970: 10_000 + second) },
            clock: { origin.advanced(by: .seconds(second)) }
        )
        let call = MeetingSignal.confirmed(MeetingEndpoint(app: .other, pid: 10, source: chrome))
        controller.refresh()
        for (index, signal) in [call, call, call, .none].enumerated() {
            second += 1
            controller.complete(try #require(controller.beginCheck()), signal: signal)
            if index == 0 {
                controller.respond(to: try #require(controller.status.offer), accept: true)
            }
        }
        #expect(events == ["finish"])
        controller.switchAnyCall(false)
        #expect(events == ["finish"] && controller.savingCallEnd && !controller.monitoring)
        controller.shutdown()
    }

    @Test func aHiddenSwitchCountsAsOffEvenIfItWasOnBefore() throws {
        let name = "test.example.any-call.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("ask", forKey: AppDelegate.meetingPreferencePrefix + "teams")
        let before = AppDelegate.meetingPreferences(in: defaults, offersAnyCall: false)
        AppDelegate.switchAnyCall(true, in: defaults)
        #expect(AnyCall.isSwitchedOn(defaults, isOffered: true))
        #expect(!AnyCall.isSwitchedOn(defaults, isOffered: false))
        #expect(AnyCall.isSwitchedOn(defaults) == AnyCall.isOffered)
        #expect(before == [.teams: .ask])
        #expect(AppDelegate.meetingPreferences(in: defaults, offersAnyCall: false) == before)
        let hidden = AppDelegate.anyCallCheck(in: defaults, isOffered: false)
        let isGone = hidden == nil
        #expect(isGone)
        let controller = MeetingController(
            preferences: before,
            eligible: { true },
            save: { _, _ in },
            anyCall: hidden,
            renew: { _, _ in true },
            endAudio: {},
            schedulesChecks: false
        )
        #expect(!controller.offersAnyCall && !controller.asksAnyCallNextStart)
        #expect(controller.preferences == before)
        #expect(try #require(controller.beginCheck()).enabled == [.teams])
    }

    @Test func switchedOffTheOldOffersKeepTheirSettings() throws {
        let name = "test.example.any-call.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefix = AppDelegate.meetingPreferencePrefix
        for (app, value) in [("teams", "always"), ("zoom", "off"), ("meet", "ask")] {
            defaults.set(value, forKey: prefix + app)
        }
        let old: [MeetingApp: MeetingPreference] = [.teams: .always, .zoom: .off, .meet: .ask]
        #expect(AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true) == old)
        defaults.set(true, forKey: AnyCall.switchKey)
        let withSwitch = AppDelegate.anyCallCheck(in: defaults, isOffered: true) != nil
        #expect(withSwitch)
        var on = old
        on[.other] = .ask
        #expect(AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true) == on)
        defaults.set("off", forKey: prefix + "other")
        #expect(AppDelegate.meetingPreferences(in: defaults, offersAnyCall: true) == on)
    }

    @Test(arguments: [
        (
            MeetingApp.zoom, "Take notes for Zoom?", "Allow This App’s Audio During Call",
            "Recall will use your microphone notes, unless the microphone is off. If the call is confirmed, it will add Zoom’s sound, including other windows. Get everyone’s consent first."
        ),
        (
            MeetingApp.meet, "Take notes for Google Meet?", "Record All Browser Sound During Call",
            "Recall will record sound from every tab in this browser, not only Meet, until the call ends. Private windows are included. Another call in this browser can keep it going. If Recall sees a blocked site or an unreadable window that your settings leave out, it leaves that sound out and uses only your microphone, unless the microphone is off. Get everyone’s consent first."
        ),
        (
            MeetingApp.teams, "Take notes for Microsoft Teams?",
            "Allow This App’s Audio During Call",
            "If the call is confirmed, Recall will add sound from this app, including other windows. Get everyone’s consent first."
        ),
    ])
    func switchedOffTheOldOffersReadAsBefore(
        _ app: MeetingApp,
        _ question: String,
        _ menuTitle: String,
        _ explanation: String
    ) throws {
        var second = 0
        let origin = ContinuousClock.Instant.now
        let controller = MeetingController(
            preferences: [app: .ask],
            eligible: { true },
            save: { _, _ in },
            renew: { _, _ in true },
            endAudio: {},
            clock: { origin.advanced(by: .seconds(second)) },
            schedulesChecks: false
        )
        second += 1
        controller.complete(
            try #require(controller.beginCheck()),
            signal: .confirmed(MeetingEndpoint(app: app, pid: 42))
        )
        let offer = try #require(controller.status.offer)
        #expect(offer.question == question)
        #expect(offer.acceptTitle == "Take Notes")
        #expect(offer.menuTitle == menuTitle)
        #expect(offer.explanation == explanation)
        #expect(!offer.microphoneIsOff)
    }

    @Test func anAppSetToOffIsNotAskedAboutAfterARestart() {
        let controller = MeetingController(
            preferences: [.other: .ask, .zoom: .off, .teams: .off, .webex: .ask],
            eligible: { true },
            save: { _, _ in },
            anyCall: { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) },
            renew: { _, _ in true },
            endAudio: {},
            schedulesChecks: false
        )
        #expect(controller.beginCheck()?.never == ["us.zoom.xos", "com.microsoft.teams2"])
    }

    @Test func notForThisAppIsRememberedAndCanBeTakenBack() throws {
        let fixture = Fixture()
        try fixture.see(call)
        fixture.controller.neverAsk(for: try #require(fixture.controller.status.offer))
        #expect(fixture.controller.status.offer == nil)
        #expect(fixture.saved == [["com.google.Chrome": "Google Chrome"]])
        #expect(fixture.controller.beginCheck()?.never == ["com.google.Chrome"])
        fixture.controller.askAgain(for: "com.google.Chrome")
        #expect(fixture.saved.last == [:])
        #expect(fixture.sounds.isEmpty)
    }

    @Test func aBrowserWithoutItsSoundSaysSo() throws {
        let fixture = Fixture()
        fixture.withoutSound = true
        try fixture.see(call)
        let offer = try #require(fixture.controller.status.offer)
        #expect(!offer.addsSound)
        #expect(offer.explanation.contains("sound stays off"))
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(call, times: 5)
        #expect(fixture.sounds.isEmpty)
        #expect(fixture.controller.status.microphoneOnly)
    }

    @Test func aBrowserCallHasItsSoundWhateverTheSettingForPrivateWindows() throws {
        let panel = try PanelSearchFixture()
        let browser = MeetingEndpoint(app: .other, pid: 10, source: chrome)
        let app = MeetingEndpoint(app: .other, pid: 20, source: slack)
        for recorded in [true, false] {
            let context = panel.context.recordingPrivateWindows(recorded)
            try Data("{}".utf8).write(
                to: context.dataDirectory.appendingPathComponent("config.json")
            )
            #expect(
                MeetingAccess.soundSource(of: browser, in: context)
                    == chrome.bundleID
            )
            #expect(MeetingAccess.soundSource(of: app, in: context) == slack.bundleID)
        }
    }

    @Test func onlyWhileSwitchedOnMeetsOwnOfferKeepsUnreadableWindows() throws {
        let meet = MeetingEndpoint(app: .meet, pid: -1, call: 3)
        let browser = MeetingEndpoint(app: .other, pid: 10, source: chrome)
        let chat = MeetingEndpoint(app: .other, pid: 20, source: slack)
        for (endpoint, keeps) in [
            (meet, true), (browser, true), (chat, false),
            (MeetingEndpoint(app: .zoom, pid: 30), false),
        ] {
            #expect(MeetingAccess.keepsPrivateWindows(in: endpoint, asksAnyCall: true) == keeps)
            #expect(!MeetingAccess.keepsPrivateWindows(in: endpoint, asksAnyCall: false))
        }
        for isOn in [true, false] {
            let origin = ContinuousClock.Instant.now
            var second = 0
            var anyCall: MeetingController.AnyCallCheck?
            if isOn { anyCall = { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) } }
            let controller = MeetingController(
                preferences: [.meet: .ask, .other: .ask],
                eligible: { true },
                micAvailable: { true },
                save: { _, _ in },
                anyCall: anyCall,
                renew: { _, _ in true },
                endAudio: {},
                now: { Date(timeIntervalSince1970: 10_000 + Double(second)) },
                clock: { origin.advanced(by: .seconds(second)) },
                schedulesChecks: false
            )
            defer { controller.shutdown() }
            func see(_ signal: MeetingSignal) throws {
                second += 1
                controller.complete(try #require(controller.beginCheck()), signal: signal)
            }
            controller.refresh()
            try see(.confirmed(meet))
            let offer = try #require(controller.status.offer)
            #expect(offer.explanation.contains("windows Recall can’t read") == isOn)
            #expect(offer.explanation.contains("an unreadable window") != isOn)
            controller.respond(to: offer, accept: true)
            for _ in 0..<3 { try see(.confirmed(meet)) }
            for _ in 0..<3 { try see(.none) }
            let review = try #require(controller.status.previous)
            #expect((review.source?.isBrowser == true) == isOn)
            #expect(review.source.map { $0.name == MeetingApp.meet.displayName } != false)
        }
    }

    @Test func theNotesOfABrowserCallSayWhatElseMayBeInThem() throws {
        let panel = try PanelSearchFixture()
        let start = Date(timeIntervalSince1970: 10_000)
        let range = try #require(MeetingNotesRange(start: start, end: start + 60))
        for (source, isBrowser) in [(chrome, true), (slack, false)] {
            let model = MeetingNotesModel(
                context: panel.context,
                range: range,
                app: .other,
                source: source,
                canAccess: { true }
            )
            #expect((model.source == MeetingNotesModel.browserNote) == isBrowser)
            #expect(model.contextText.contains("private windows") == isBrowser)
        }
    }

    @Test func theNotesSayWhenTheRecordingEndedByItself() throws {
        let panel = try PanelSearchFixture()
        let start = Date(timeIntervalSince1970: 10_000)
        let range = try #require(MeetingNotesRange(start: start, end: start + 60))
        for minutes in [30, nil] {
            let model = MeetingNotesModel(
                context: panel.context,
                range: range,
                app: .other,
                source: chrome,
                ranOut: minutes,
                canAccess: { true }
            )
            let isSaid = model.notices.contains { $0.contains("30 minutes or more") }
            #expect(isSaid == (minutes != nil))
            #expect(model.contextText.contains("the rest isn’t in these notes") == (minutes != nil))
        }
    }

    @Test func anExcludedAppIsNeitherAskedAboutNorHeard() throws {
        let panel = try PanelSearchFixture()
        var config = panel.context.config
        config.exclusions.bundleIDs.insert(slack.bundleID)
        let context = CaptureContext(
            config: config,
            hardware: panel.context.hardware,
            database: panel.context.database,
            mediaFiles: panel.context.mediaFiles
        )
        try Data("{}".utf8).write(to: context.dataDirectory.appendingPathComponent("config.json"))
        let access = try #require(MeetingAccess(context))
        #expect(!access.mayAsk(about: slack.bundleID))
        #expect(access.mayAsk(about: chrome.bundleID))
        let app = MeetingEndpoint(app: .other, pid: 20, source: slack)
        #expect(MeetingAccess.soundSource(of: app, in: context) == nil)
    }
}

@MainActor
struct AnyCallHoldTests {
    @MainActor
    private final class Fixture {
        let origin = ContinuousClock.Instant.now
        let start = Date(timeIntervalSince1970: 10_000)
        var tracker = AnyCallTracker()
        var second = 0.0
        var isBlocked = false
        var wasBlocked = false
        var isRefused = false
        var events = [String]()
        lazy var controller = MeetingController(
            preferences: [.other: .ask, .teams: .ask, .meet: .ask],
            eligible: { true },
            save: { _, _ in },
            anyCall: { ordinary, _, _, _ in AnyCallAnswer(signal: ordinary) },
            renew: { [unowned self] _, continuing in
                guard !isBlocked, !isRefused else { return false }
                events.append(continuing ? "keep" : "start")
                return true
            },
            waitUnclear: { [unowned self] _ in
                guard !isBlocked, !isRefused else { return false }
                events.append("wait")
                return true
            },
            isBlocked: { [unowned self] _ in isBlocked || wasBlocked },
            endAudio: { [unowned self] in events.append("drop") },
            finishAudio: { [unowned self] report in
                events.append("finish")
                report(true)
                return {}
            },
            now: { [unowned self] in start.addingTimeInterval(second) },
            clock: { [unowned self] in origin.advanced(by: .seconds(second)) },
            schedulesChecks: false
        )

        func see(
            _ users: [CallSoundUser]?,
            connected: Set<Int32> = [],
            ordinary: MeetingSignal = .none,
            reader: MeetingDoubt? = nil,
            ticking: Bool = false,
            taking length: Double = 0,
            times: Int = 1
        ) throws {
            for _ in 0..<times {
                second += 1
                let check = try #require(controller.beginCheck())
                let answer = tracker.check(
                    users,
                    connected: connected,
                    isKnownCall: false,
                    accepted: check.accepted,
                    refused: check.refused,
                    interrupted: check.interrupted,
                    holding: check.holding,
                    kept: check.kept,
                    stopped: check.stopped,
                    now: origin.advanced(by: .seconds(second))
                )
                let signal = AnyCall.merged(answer, accepted: check.accepted, ordinary: ordinary)
                let doubt = AnyCall.reason(
                    for: signal,
                    accepted: check.accepted,
                    own: tracker.doubt,
                    reader: reader
                )
                let finished = second + length
                while ticking, second + 1 < finished {
                    second += 1
                    #expect(controller.beginCheck() == nil)
                }
                second = finished
                controller.complete(
                    check,
                    signal: signal,
                    doubt: doubt,
                    mutedFor: tracker.mutedFor,
                    isLive: tracker.isLive,
                    isSeen: tracker.isSeen,
                    ranOut: tracker.ranOut
                )
            }
        }

        func join(_ users: [CallSoundUser], connected: Set<Int32> = []) throws -> Date {
            try see(users, connected: connected, times: 6)
            controller.respond(to: try #require(controller.status.offer), accept: true)
            try see(users, connected: connected, times: 3)
            #expect(events == ["start", "keep", "keep"])
            events = []
            return start.addingTimeInterval(second)
        }
    }

    private let inChrome = [CallSoundUser(source: chrome, input: true, output: true)]
    private let inSlack = [CallSoundUser(source: slack, input: true, output: true)]
    private let teams = MeetingSignal.confirmed(MeetingEndpoint(app: .teams, pid: 42))

    @Test func nothingAfterTheLastReadableCheckIsKeptWhenTheCallIsOver() throws {
        let fixture = Fixture()
        let last = try fixture.join(inSlack)
        try fixture.see(nil, times: 3)
        #expect(fixture.events == ["wait", "wait", "wait"])
        try fixture.see([], times: 1)
        try fixture.see([], times: 1)
        #expect(!fixture.events.contains("keep"))
        #expect(fixture.events.last == "finish")
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.controller.status.previous?.end == last)
    }

    @Test func aShortUnreadableMomentKeepsTheSoundOnceTheCallIsSeenAgain() throws {
        let fixture = Fixture()
        _ = try fixture.join(inSlack)
        try fixture.see(nil, times: 3)
        try fixture.see(inSlack)
        #expect(fixture.events == ["wait", "wait", "wait", "keep"])
    }

    @Test func aBrowserUnreadableTwiceEndsAtTheLastReadableCheck() throws {
        let fixture = Fixture()
        let last = try fixture.join(inChrome, connected: [10])
        try fixture.see(nil, times: 2)
        #expect(fixture.events == ["wait", "finish"])
        #expect(fixture.controller.status.previous?.end == last)
    }

    @Test(arguments: [true, false])
    func soundWithoutTheConnectionIsKeptOnlyIfItComesBack(returns: Bool) throws {
        let fixture = Fixture()
        let last = try fixture.join(inChrome, connected: [10])
        try fixture.see(inChrome, times: 4)
        #expect(fixture.events == ["wait", "wait", "wait", "wait"])
        try fixture.see(inChrome, connected: returns ? [10] : [])
        #expect(fixture.events.last == (returns ? "keep" : "finish"))
        if !returns { #expect(fixture.controller.status.previous?.end == last) }
    }

    @Test func anotherCallsSignsNeitherEndNorTakeOverAHeldCall() throws {
        let fixture = Fixture()
        _ = try fixture.join(inSlack)
        try fixture.see(nil, ordinary: teams)
        try fixture.see(nil, ordinary: .uncertain, reader: .severalCalls)
        #expect(fixture.events == ["wait", "wait"])
        try fixture.see(inSlack, ordinary: .uncertain, reader: .otherMicrophone)
        #expect(fixture.events == ["wait", "wait", "keep"])
        #expect(fixture.controller.status.active?.source == slack)
    }

    @Test func aCallEndsCleanlyWhileAnotherProgramHoldsTheMicrophone() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(
            [CallSoundUser(source: chrome, input: false, output: true)],
            ordinary: .uncertain,
            reader: .otherMicrophone,
            times: 2
        )
        #expect(fixture.events == ["wait", "finish"])
        #expect(fixture.controller.status.active == nil)
    }

    @Test func soundNeverStartsInAnUnreadableMoment() throws {
        let fixture = Fixture()
        try fixture.see(inSlack, times: 6)
        let offer = try #require(fixture.controller.status.offer)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(nil)
        #expect(fixture.events.isEmpty)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(inSlack)
        #expect(fixture.events == ["start"])
        #expect(fixture.controller.status.active?.source == slack)
    }

    @Test func aClickWhileTheConnectionIsGoneStartsOnceItIsBack() throws {
        let fixture = Fixture()
        try fixture.see(inChrome, connected: [10], times: 6)
        try fixture.see(inChrome)
        let offer = try #require(fixture.controller.status.offer)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(inChrome, times: 2)
        #expect(fixture.events.isEmpty)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(inChrome, connected: [10])
        #expect(fixture.events == ["start"])
    }

    @Test func aLongMutedCallAsksWhetherItIsOver() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_499)
        #expect(fixture.controller.status.reminder == nil)
        try fixture.see(muted, connected: [10])
        let first = try #require(fixture.controller.status.reminder)
        #expect(first.minutes == 25)
        #expect(first.explanation.contains("Google Chrome"))
        #expect(fixture.events.last == "keep")
        fixture.controller.keepRecording(first)
        #expect(fixture.controller.status.reminder == nil)
        try fixture.see(muted, connected: [10], times: 1_499)
        #expect(fixture.controller.status.reminder == nil)
        try fixture.see(muted, connected: [10])
        let second = try #require(fixture.controller.status.reminder)
        #expect(second.minutes == 50)
        fixture.controller.stop(second.episode)
        #expect(fixture.controller.status.reminder == nil)
        #expect(!fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10], times: 60)
        #expect(fixture.controller.status.offer == nil)
    }

    @Test func speakingAgainTakesTheReminderAway() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_500)
        #expect(fixture.controller.status.reminder != nil)
        try fixture.see(inChrome, connected: [10])
        #expect(fixture.controller.status.reminder == nil)
        #expect(fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10], times: 1_499)
        #expect(fixture.controller.status.reminder == nil)
    }

    @Test func soundStoppedDuringAHeldMomentStaysOffForTheCall() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(inChrome)
        #expect(fixture.events == ["wait"])
        fixture.isBlocked = true
        try fixture.see(inChrome)
        #expect(fixture.controller.status.soundStopped)
        fixture.isBlocked = false
        fixture.events = []
        try fixture.see(inChrome, connected: [10], times: 3)
        try fixture.see(nil, times: 3)
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect(!fixture.events.contains("start") && !fixture.events.contains("keep"))
        #expect(fixture.controller.status.offer == nil)
        #expect(fixture.controller.status.soundStopped)
    }

    @Test func aCallGivenUpDoesNotHideAnotherApp() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.isBlocked = true
        try fixture.see(inChrome, connected: [10])
        #expect(fixture.controller.status.soundStopped)
        fixture.isBlocked = false
        try fixture.see(inChrome, connected: [10], taking: 1.2)
        #expect(!fixture.controller.status.inCall)
        try fixture.see(inChrome + inSlack, connected: [10], times: 8)
        #expect(fixture.controller.status.offer?.endpoint.source == slack)
    }

    @Test func keepingARecordingGoesOnButRemembersTheBreak() throws {
        let fixture = Fixture()
        let silent = [CallSoundUser(source: chrome, input: false, output: false)]
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(silent, connected: [10], times: 10)
        try fixture.see(muted, connected: [10], times: 1_490)
        fixture.controller.keepRecording(try #require(fixture.controller.status.reminder))
        try fixture.see(muted, connected: [10], times: 1_000)
        #expect(fixture.controller.status.inCall)
        #expect(fixture.events.last == "keep")
        try fixture.see(inChrome, connected: [10])
        #expect(!fixture.controller.status.inCall)
        fixture.events = []
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect(!fixture.events.contains("start") && !fixture.events.contains("keep"))
    }

    @Test func keepingAnUnbrokenRecordingNeedsNoNewAnswer() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_500)
        fixture.controller.keepRecording(try #require(fixture.controller.status.reminder))
        try fixture.see(muted, connected: [10], times: 1_000)
        try fixture.see(inChrome, connected: [10])
        #expect(fixture.controller.status.inCall && fixture.events.last == "keep")
    }

    @Test func aKeptRecordingEndsThirtyMinutesAfterTheClick() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_500)
        fixture.controller.keepRecording(try #require(fixture.controller.status.reminder))
        try fixture.see(muted, connected: [10], times: 1_800)
        #expect(fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10])
        #expect(!fixture.controller.status.inCall)
        #expect(fixture.controller.status.previous?.ranOut == 30)
    }

    @Test(arguments: [true, false])
    func aCallWithoutAnyMicrophoneCountsFromWhenItWasNoticed(isKept: Bool) throws {
        let fixture = Fixture()
        let listening = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(listening, connected: [10])
        try fixture.see(listening, connected: [10], times: 1_496)
        #expect(fixture.controller.status.reminder == nil)
        try fixture.see(listening, connected: [10])
        let reminder = try #require(fixture.controller.status.reminder)
        #expect(reminder.minutes == 25)
        if isKept { fixture.controller.keepRecording(reminder) }
        try fixture.see(listening, connected: [10], times: isKept ? 1_800 : 299)
        #expect(fixture.controller.status.inCall && fixture.events.last == "keep")
        try fixture.see(listening, connected: [10])
        #expect(!fixture.controller.status.inCall)
        #expect(fixture.controller.status.previous?.ranOut == 30)
    }

    @Test func aMicrophoneBackAtMinuteTwentyNineStartsTheTimeAgain() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_739)
        try fixture.see(inChrome, connected: [10])
        #expect(fixture.controller.status.reminder == nil)
        try fixture.see(muted, connected: [10], times: 1_799)
        #expect(fixture.controller.status.inCall && fixture.events.last == "keep")
        try fixture.see(muted, connected: [10])
        #expect(fixture.controller.status.previous?.ranOut == 30)
    }

    @Test func aCallThatWasHungUpDoesNotSayItRanOut() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_790)
        try fixture.see(muted, times: 2)
        let review = try #require(fixture.controller.status.previous)
        #expect(review.ranOut == nil)
    }

    @Test func anAppWithoutASignSaysThatItsRecordingRanOut() throws {
        let fixture = Fixture()
        _ = try fixture.join(inSlack)
        let playing = [CallSoundUser(source: slack, input: false, output: true)]
        try fixture.see(playing, times: 120)
        #expect(fixture.controller.status.previous?.ranOut == 2)
    }

    @Test func aBlockedSiteStopsItsAppThroughFailedChecksAndMuting() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(nil)
        fixture.wasBlocked = true
        try fixture.see(nil)
        #expect(fixture.controller.status.soundStopped)
        fixture.events = []
        try fixture.see([], times: 60)
        try fixture.see(inChrome, connected: [10], times: 300)
        #expect(fixture.controller.status.offer == nil && !fixture.controller.status.inCall)
        #expect(!fixture.events.contains("start"))
        try fixture.see([], times: 300)
        try fixture.see(inChrome, connected: [10], times: 8)
        #expect(fixture.controller.status.offer != nil)
    }

    @Test func theSameCallIsNotAskedAboutAgainAfterALastLookFoundABlockedSite() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(nil, times: 2)
        #expect(!fixture.controller.status.inCall)
        fixture.wasBlocked = true
        try fixture.see(inChrome, connected: [10], times: 1_500)
        #expect(fixture.controller.status.offer == nil && !fixture.events.contains("start"))
        try fixture.see([], times: 20)
        try fixture.see(inChrome, connected: [10], times: 8)
        #expect(fixture.controller.status.offer != nil)
    }

    @Test func aStoppedCallThatRanOutIsNotAskedAboutAgain() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = true
        try fixture.see(muted, connected: [10], times: 1_801)
        #expect(!fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10], times: 1_500)
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect(fixture.controller.status.offer == nil && !fixture.controller.status.inCall)
    }

    @Test func aCallThatStartsDuringTheStopIsAskedAboutWhenTheStopIsOver() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = true
        try fixture.see(inChrome, connected: [10])
        try fixture.see([], times: 480)
        try fixture.see(inChrome, connected: [10], times: 100)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(inChrome, connected: [10], times: 40)
        #expect(fixture.controller.status.offer?.endpoint.source == chrome)
        #expect(!fixture.events.contains("start"))
    }

    @Test(arguments: ["question", "click", "held", "recording"])
    func turningTheSwitchOffStopsEveryMoment(_ moment: String) throws {
        let fixture = Fixture()
        if moment == "question" || moment == "click" {
            try fixture.see(inChrome, connected: [10], times: 6)
        } else {
            _ = try fixture.join(inChrome, connected: [10])
        }
        let offer = fixture.controller.status.offer
        if moment == "click" {
            fixture.controller.respond(to: try #require(offer), accept: true)
            try fixture.see(inChrome)
        }
        if moment == "held" { try fixture.see(inChrome) }
        fixture.events = []
        fixture.controller.switchAnyCall(false)
        #expect(fixture.controller.status.offer == nil && !fixture.controller.status.inCall)
        #expect(fixture.events == (offer == nil ? ["drop"] : []))
        if let offer { fixture.controller.respond(to: offer, accept: true) }
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect(!fixture.events.contains("start") && !fixture.events.contains("keep"))
        #expect(fixture.controller.status.offer == nil && !fixture.controller.status.inCall)
    }

    @Test func turningTheSwitchOffForgetsABlockedSitesStop() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = true
        try fixture.see(inChrome, connected: [10])
        fixture.controller.switchAnyCall(false)
        fixture.second += 1
        fixture.controller.complete(
            try #require(fixture.controller.beginCheck()),
            signal: .none
        )
        fixture.second += 1
        fixture.controller.complete(
            try #require(fixture.controller.beginCheck()),
            signal: .confirmed(MeetingEndpoint(app: .meet, pid: 10, call: 3))
        )
        #expect(fixture.controller.status.offer?.endpoint.app == .meet)
    }

    @Test func aStoppedBrowserHidesNoOtherApp() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = true
        try fixture.see(inChrome, connected: [10])
        try fixture.see([], times: 10)
        try fixture.see(inChrome + inSlack, connected: [10], times: 8)
        #expect(fixture.controller.status.offer?.endpoint.source == slack)
    }

    @Test(arguments: [true, false])
    func aBlockedSiteInTheLastLookStopsItsAppToo(wasBlocked: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(nil, times: 2)
        #expect(!fixture.controller.status.inCall)
        fixture.wasBlocked = wasBlocked
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect((fixture.controller.status.offer == nil) == wasBlocked)
    }

    @Test(arguments: [true, false])
    func aBlockedSiteFoundBetweenTheClickAndTheStartStartsNothing(wasBlocked: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(nil, times: 2)
        try fixture.see(inChrome, connected: [10], times: 6)
        fixture.controller.respond(to: try #require(fixture.controller.status.offer), accept: true)
        fixture.wasBlocked = wasBlocked
        fixture.events = []
        try fixture.see(inChrome, connected: [10], times: 3)
        #expect(fixture.events.contains("start") == !wasBlocked)
        #expect(!wasBlocked || !fixture.events.contains("keep"))
    }

    @Test(arguments: [true, false])
    func aBlockedSiteStopsGoogleMeetsOwnOfferToo(wasBlocked: Bool) throws {
        let fixture = Fixture()
        let room = MeetingSignal.confirmed(MeetingEndpoint(app: .meet, pid: 10, call: 3))
        func see(_ signal: MeetingSignal, times: Int = 1) throws {
            for _ in 0..<times {
                fixture.second += 1
                fixture.controller.complete(
                    try #require(fixture.controller.beginCheck()),
                    signal: signal
                )
            }
        }
        try see(room)
        fixture.controller.respond(to: try #require(fixture.controller.status.offer), accept: true)
        try see(room, times: 2)
        #expect(fixture.events == ["start", "keep"])
        fixture.wasBlocked = wasBlocked
        try see(.uncertain)
        try see(room, times: 10)
        #expect((fixture.controller.status.offer == nil) == wasBlocked)
    }

    @Test func theNotesSayThatABlockedSiteStoppedTheSoundWhenTheyEndRightAfter() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = true
        fixture.controller.suspend()
        #expect(fixture.controller.status.previous?.soundLost == true)
    }

    @Test func aClickAfterSecondsNobodySawStartsNothing() throws {
        let fixture = Fixture()
        try fixture.see(inSlack, times: 6)
        let offer = try #require(fixture.controller.status.offer)
        try fixture.see(nil, times: 4)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(inSlack)
        #expect(fixture.events.isEmpty)
        try fixture.see(inSlack)
        #expect(fixture.controller.status.offer != nil && fixture.events.isEmpty)
    }

    @Test func aClickWhileAChatAppIsQuietWaitsForMoreThanSound() throws {
        let fixture = Fixture()
        try fixture.see(inSlack, times: 6)
        try fixture.see([])
        fixture.controller.respond(to: try #require(fixture.controller.status.offer), accept: true)
        try fixture.see([CallSoundUser(source: slack, input: false, output: true)])
        #expect(fixture.events.isEmpty)
        try fixture.see(inSlack)
        #expect(fixture.events == ["start"])
    }

    @Test func aReminderNobodyAnswersStaysUntilTheRecordingEnds() throws {
        let fixture = Fixture()
        let silent = [CallSoundUser(source: chrome, input: false, output: false)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(silent, connected: [10], times: 1_500)
        #expect(fixture.controller.status.reminder != nil)
        try fixture.see(silent, connected: [10], times: 299)
        #expect(fixture.controller.status.reminder != nil)
        #expect(fixture.controller.status.inCall)
        try fixture.see(silent, connected: [10])
        #expect(fixture.controller.status.reminder == nil)
        #expect(!fixture.controller.status.inCall)
    }

    @Test func aLongMutedCallEndsAndIsAskedAboutOnceMore() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, connected: [10], times: 1_799)
        #expect(fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10])
        #expect(!fixture.controller.status.inCall)
        #expect(fixture.controller.status.previous?.ranOut == 30)
        try fixture.see(muted, connected: [10], times: 6)
        #expect(fixture.controller.status.offer?.endpoint.source == chrome)
        try fixture.see(muted, connected: [10], times: 900)
        #expect(fixture.controller.status.offer == nil && !fixture.controller.status.inCall)
    }

    @Test(arguments: [true, false])
    func aCallWithABlockedSiteIsNotAskedAboutAgainAfterAPause(wasBlocked: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = wasBlocked
        fixture.controller.suspend()
        fixture.second += 30
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect((fixture.controller.status.offer == nil) == wasBlocked)
        #expect(!fixture.events.contains("start"))
    }

    @Test(arguments: [true, false])
    func aSlowCheckAfterABlockedSiteAsksNothing(wasBlocked: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        fixture.wasBlocked = wasBlocked
        try fixture.see(inChrome, connected: [10], taking: 6.5)
        #expect(!fixture.controller.status.inCall)
        try fixture.see(inChrome, connected: [10], times: 60)
        #expect((fixture.controller.status.offer == nil) == wasBlocked)
    }

    @Test(arguments: [false, true])
    func afterALockWhileRecallHungTheCallIsAskedAboutAgain(checkIsRunning: Bool) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        let controller = fixture.controller
        fixture.second += 1
        let check = checkIsRunning ? try #require(controller.beginCheck()) : nil
        fixture.second += 20
        controller.suspend()
        if let check, let call = check.accepted {
            controller.complete(check, signal: .confirmed(call))
        }
        #expect(!controller.status.inCall)
        fixture.second += 30
        try fixture.see(inChrome, connected: [10], times: 8)
        #expect(!fixture.events.contains("start") && !fixture.events.contains("keep"))
        #expect(!fixture.events.contains("finish"))
        let offer = try #require(controller.status.offer)
        #expect(offer.endpoint.source == chrome)
        controller.respond(to: offer, accept: true)
        try fixture.see(inChrome, connected: [10], times: 2)
        #expect(fixture.events.suffix(2) == ["start", "keep"])
    }

    enum LongCheck: CaseIterable, Sendable {
        case over, tooLong, blocked, refused, stopped, paused
    }

    @Test(arguments: [1.2, 1.6, 2.5, 3.0, 3.9])
    func aCallGoesOnAfterACheckThatTookLong(_ length: Double) throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(inChrome, connected: [10], ticking: true, taking: length)
        #expect(fixture.controller.status.inCall)
        #expect(!fixture.events.contains("keep"))
        #expect(fixture.events.allSatisfy { $0 == "wait" })
        try fixture.see(inChrome, connected: [10], times: 8)
        #expect(fixture.events.last == "keep")
        #expect(!fixture.events.contains("drop") && !fixture.events.contains("finish"))
        #expect(!fixture.events.contains("start"))
        #expect(fixture.controller.status.offer == nil)
    }

    @Test(arguments: LongCheck.allCases)
    func aLongCheckKeepsNothingThatIsNotConfirmed(_ moment: LongCheck) throws {
        let fixture = Fixture()
        let last = try fixture.join(inChrome, connected: [10])
        let controller = fixture.controller
        fixture.second += 1
        let check = try #require(controller.beginCheck())
        fixture.second += 1
        #expect(controller.beginCheck() == nil)
        #expect(fixture.events == ["wait"])
        fixture.events = []
        switch moment {
        case .over:
            fixture.second += 1
            controller.complete(check, signal: .none)
        case .tooLong:
            for _ in 1...6 {
                fixture.second += 1
                #expect(controller.beginCheck() == nil)
            }
        case .blocked, .refused:
            fixture.isBlocked = moment == .blocked
            fixture.isRefused = moment == .refused
            for step in [1, 1, 0.5] {
                fixture.second += step
                #expect(controller.beginCheck() == nil)
            }
        case .stopped: controller.stop(try #require(controller.status.episode))
        case .paused: controller.suspend()
        }
        #expect(!fixture.events.contains("keep") && !fixture.events.contains("start"))
        let saves = moment == .over || moment == .tooLong
        #expect(fixture.events.contains(saves ? "finish" : "drop"))
        #expect(!fixture.events.contains(saves ? "drop" : "finish"))
        if saves { #expect(controller.status.previous?.end == last) }
        #expect(!controller.status.inCall || controller.status.microphoneOnly)
    }

    @Test func twoLongChecksInARowKeepWhatWasConfirmed() throws {
        let fixture = Fixture()
        let last = try fixture.join(inChrome, connected: [10])
        try fixture.see(inChrome, connected: [10], ticking: true, taking: 2.5, times: 2)
        #expect(fixture.events.last == "finish")
        #expect(!fixture.events.contains("drop") && !fixture.events.contains("keep"))
        #expect(!fixture.controller.status.inCall)
        #expect(fixture.controller.status.previous?.end == last)
        try fixture.see(inChrome, connected: [10], times: 2)
        #expect(fixture.controller.status.offer?.endpoint.source == chrome)
        #expect(!fixture.events.contains("start"))
    }

    @Test func soundThatFailsInAHeldMomentIsAskedAboutAgain() throws {
        let fixture = Fixture()
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(inChrome)
        fixture.isRefused = true
        try fixture.see(inChrome)
        fixture.isRefused = false
        try fixture.see(inChrome, connected: [10], times: 8)
        #expect(fixture.controller.status.offer?.endpoint.source == chrome)
    }

    @Test func theQuestionAfterARecordedCallWaitsLonger() throws {
        let fixture = Fixture()
        let muted = [CallSoundUser(source: chrome, input: false, output: true)]
        _ = try fixture.join(inChrome, connected: [10])
        try fixture.see(muted, times: 2)
        #expect(!fixture.controller.status.inCall)
        try fixture.see(muted, connected: [10], times: 6)
        let again = try #require(fixture.controller.status.offer)
        try fixture.see(muted, connected: [10], times: 200)
        try fixture.see(muted, connected: [10], taking: 1.5)
        try fixture.see(muted, connected: [10], times: 90)
        #expect(fixture.controller.status.offer == again)
        try fixture.see(muted, connected: [10], times: 20)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(muted, connected: [10], times: 60)
        #expect(fixture.controller.status.offer == nil)
    }

    @Test(arguments: [1.2, 3.0, 6.0])
    func theQuestionStaysWhileChecksTakeLong(_ length: Double) throws {
        let fixture = Fixture()
        try fixture.see(inChrome, connected: [10], times: 6)
        let offer = try #require(fixture.controller.status.offer)
        try fixture.see(inChrome, connected: [10], ticking: true, taking: length, times: 5)
        #expect(fixture.controller.status.offer == offer)
        #expect(fixture.events.isEmpty)
        fixture.controller.respond(to: offer, accept: true)
        #expect(fixture.events.isEmpty)
        try fixture.see(inChrome, connected: [10], times: 2)
        #expect(fixture.events == ["start", "keep"])
    }

    @Test(arguments: [true, false], [1.2, 3.0])
    func aClickAfterASlowCheckThatSawNoCallWaitsForTheCall(
        isReadable: Bool,
        _ length: Double
    ) throws {
        let fixture = Fixture()
        let playing = [CallSoundUser(source: slack, input: false, output: true)]
        try fixture.see(inSlack, times: 6)
        let offer = try #require(fixture.controller.status.offer)
        try fixture.see(isReadable ? [] : nil, ticking: true, taking: length)
        #expect(fixture.controller.status.offer == offer)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(playing, times: 10)
        #expect(fixture.events.isEmpty)
        #expect(!fixture.controller.status.inCall)
    }

    @Test func aLateClickStartsNothingWhenTheCallIsOver() throws {
        let fixture = Fixture()
        try fixture.see(inChrome, connected: [10], times: 6)
        let offer = try #require(fixture.controller.status.offer)
        try fixture.see(inChrome, connected: [10], times: 58)
        fixture.second += 1
        let check = try #require(fixture.controller.beginCheck())
        fixture.controller.respond(to: offer, accept: true)
        fixture.controller.complete(check, signal: .none)
        try fixture.see([], times: 8)
        #expect(fixture.events.isEmpty)
        #expect(!fixture.controller.status.inCall && fixture.controller.status.offer == nil)
    }

    @Test func aLongCheckThatSeesNoCallTakesTheQuestionAway() throws {
        let fixture = Fixture()
        try fixture.see(inChrome, connected: [10], times: 6)
        #expect(fixture.controller.status.offer != nil)
        fixture.second += 1
        let check = try #require(fixture.controller.beginCheck())
        fixture.second += 3
        fixture.controller.complete(check, signal: .none)
        #expect(fixture.controller.status.offer == nil)
        #expect(fixture.events.isEmpty)
    }

    @Test func aKeptClickStartsNothingWhileOnlySoundGoesOn() throws {
        let fixture = Fixture()
        let playing = [CallSoundUser(source: slack, input: false, output: true)]
        try fixture.see(inSlack, times: 6)
        let offer = try #require(fixture.controller.status.offer)
        fixture.controller.respond(to: offer, accept: true)
        try fixture.see(nil)
        try fixture.see(playing)
        #expect(fixture.controller.status.offer == nil)
        try fixture.see(playing, times: 10)
        #expect(fixture.events.isEmpty)
        #expect(!fixture.controller.status.inCall)
    }
}
