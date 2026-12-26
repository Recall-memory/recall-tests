import Darwin
import Testing

@testable import RecallApp

struct MeetLookupTests {
    private struct Result: Equatable {
        var found: [Int32]
        var questions = 0
        var waits = 0
        var log: [String] = []
    }

    private static func process(
        path: String = "/Browser",
        started: Double = 100
    ) -> ZoomCall.Program {
        ZoomCall.Program(pid: 11, path: path, user: 501, started: started)
    }

    private func look(
        _ answers: [[Int32]],
        copies: Int = 1,
        processes: [ZoomCall.Program?] = [process()]
    ) -> Result {
        var result = Result(found: [])
        var looks = 0
        result.found = MeetSource.running(
            .chrome,
            audio: 11,
            apps: { id in
                #expect(id == "com.google.Chrome")
                defer { result.questions += 1 }
                return answers[min(result.questions, answers.count - 1)]
            },
            copies: { id in
                #expect(id == "com.google.Chrome")
                return copies
            },
            process: { pid in
                #expect(pid == 11)
                defer { looks += 1 }
                return processes[min(looks, processes.count - 1)]
            },
            wait: { result.waits += 1 },
            log: { result.log.append($0) }
        )
        return result
    }

    private let again = "macOS had no answer for a moment, asked again"

    @Test func aListWithAnAppIsTakenAtOnce() {
        #expect(look([[10]]) == Result(found: [10], questions: 1))
        #expect(look([[10, 12], [10]]) == Result(found: [10, 12], questions: 1))
    }

    @Test(arguments: 1...5)
    func anEmptyListIsAskedForAgainWhileTheBrowserIsOpen(missing: Int) {
        let answers = Array(repeating: [Int32](), count: missing) + [[10]]
        #expect(
            look(answers)
                == Result(found: [10], questions: missing + 1, waits: missing, log: [again])
        )
    }

    @Test func fiveMoreEmptyListsAreEnough() {
        #expect(
            look([[]])
                == Result(found: [], questions: 6, waits: 5, log: ["macOS has no answer"])
        )
    }

    @Test func aBrowserThatIsNotOpenIsNotAskedForAgain() {
        #expect(look([[], [10]], copies: 0) == Result(found: [], questions: 1))
    }

    @Test func aRepeatedListMustHaveEveryOpenCopy() {
        #expect(
            look([[], [10], [10, 12]], copies: 2)
                == Result(found: [10, 12], questions: 3, waits: 2, log: [again])
        )
        #expect(
            look([[], [10]], copies: 2)
                == Result(found: [], questions: 6, waits: 5, log: ["macOS has no answer"])
        )
    }

    private func safaris(_ answers: [[Int32]], copies: Int = 1) -> [Int32]? {
        var questions = 0
        let user = MeetingSignalHardware.SoundUser(
            pid: getppid(),
            bundle: "com.apple.WebKit.GPU",
            input: true,
            output: true
        )
        let activity = MeetingSignalHardware.activity(
            of: [user],
            meet: true,
            browser: { audio, bundle in
                MeetSource(
                    audio: audio,
                    bundle: bundle,
                    apps: { _ in
                        defer { questions += 1 }
                        return answers[min(questions, answers.count - 1)]
                    },
                    copies: { _ in copies }
                )
            }
        )
        return activity?.meets.map(\.pid)
    }

    @Test func aMeetCallKeepsItsBrowserAfterAnEmptyList() {
        #expect(safaris([[20]]) == [20])
        #expect(safaris([[], [20]]) == [20])
        #expect(safaris([[]]) == nil)
        #expect(safaris([[], [20]], copies: 0) == nil)
        #expect(safaris([[], [20], [20, 21]], copies: 2) == nil)
        #expect(safaris([[20, 21]], copies: 2) == nil)
    }

    @Test func soundFromAnotherProgramIsNotTrusted() {
        let gone = ["its process is gone or changed"]
        #expect(look([[], [10]], processes: [nil]) == Result(found: [], questions: 1, log: gone))
        for later in [nil, Self.process(started: 101), Self.process(path: "/bin/ls")] {
            #expect(
                look([[], [10]], processes: [Self.process(), later])
                    == Result(found: [], questions: 2, waits: 1, log: gone)
            )
        }
    }
}
