import Foundation
import IOKit.pwr_mgt
import Testing

@testable import RecallApp

struct UnclearReadingTests {
    private typealias User = MeetingSignalHardware.SoundUser

    private func doubt(
        users: [User]?,
        held: [NSNumber: [[String: Any]]]? = [:]
    ) -> MeetingDoubt? {
        var found: MeetingDoubt?
        let snapshot = MeetingSignalHardware.sample(
            enabled: [.teams],
            access: { nil },
            users: { users },
            held: { held },
            note: { found = $0 }
        )
        #expect((snapshot == nil) == (found != nil))
        return found
    }

    @Test func eachFailedStepHasItsOwnWords() {
        #expect(doubt(users: nil) == .soundList)
        let nameless = User(pid: 9, bundle: nil, input: false, output: true)
        #expect(doubt(users: [nameless]) == .namelessProgram)
        let other = User(pid: 9, bundle: "com.example.call", input: true, output: false)
        #expect(doubt(users: [other]) == .otherMicrophone)
        let gone = User(pid: -1, bundle: "com.microsoft.teams2", input: true, output: true)
        #expect(doubt(users: [gone]) == .callAppLookup)
        #expect(doubt(users: [], held: nil) == .powerList)
        #expect(doubt(users: [], held: [9: [["Level": 255]]]) == .powerEntry)
        #expect(doubt(users: []) == nil)
        #expect(Set(MeetingDoubt.allCases.map(\.rawValue)).count == MeetingDoubt.allCases.count)
    }

    @Test func aCallBrowserThatIsNotFoundIsNotAnotherProgram() {
        var found: [MeetingDoubt] = []
        for bundle in ["com.google.Chrome.helper", "com.example.call"] {
            let activity = MeetingSignalHardware.activity(
                of: [User(pid: 9, bundle: bundle, input: true, output: true)],
                meet: true,
                path: { _ in nil },
                browser: { _, _ in nil },
                note: { found.append($0) }
            )
            #expect(activity == nil)
        }
        #expect(found == [.callAppLookup, .otherMicrophone])
    }

    private struct Answer: Equatable {
        let signal: MeetingSignal
        let doubt: MeetingDoubt?
    }

    private func answer(_ samples: [MeetingSignalSnapshot]) -> Answer {
        let turn = Turn()
        var found: MeetingDoubt?
        let signal = MeetingSignalReader(sample: { samples[turn.next() % samples.count] })
            .read(enabled: [.teams, .webex]) { found = $0 }
        return Answer(signal: signal, doubt: found)
    }

    private func snapshot(
        _ apps: [MeetingApp] = [.teams],
        output: Bool = true,
        signs: Int = 1
    ) -> MeetingSignalSnapshot {
        MeetingSignalSnapshot(
            processes: apps.enumerated().map { index, app in
                MeetingSignalProcess(
                    endpoint: MeetingEndpoint(app: app, pid: 42 + Int32(index)),
                    input: true,
                    output: output
                )
            },
            assertions: (0..<signs).map { _ in
                MeetingSignalAssertion(
                    pid: 42,
                    name: MeetingApp.teams.callAssertionName ?? "",
                    type: "PreventUserIdleDisplaySleep",
                    level: Int(kIOPMAssertionLevelOn)
                )
            }
        )
    }

    @Test func anUnclearAnswerSaysWhy() {
        func unclear(_ doubt: MeetingDoubt) -> Answer { Answer(signal: .uncertain, doubt: doubt) }
        #expect(answer([snapshot(), snapshot(output: false)]) == unclear(.changedPrograms))
        #expect(answer([snapshot(), snapshot(signs: 0)]) == unclear(.changedSign))
        #expect(answer([snapshot([.teams, .webex])]) == unclear(.severalCalls))
        #expect(answer([snapshot(signs: 2)]) == unclear(.missingSign))
        #expect(answer([snapshot([])]) == unclear(.callAppQuiet))
        let teams = MeetingEndpoint(app: .teams, pid: 42)
        #expect(answer([snapshot()]) == Answer(signal: .confirmed(teams), doubt: nil))
    }

    private final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var value = -1
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }
}
