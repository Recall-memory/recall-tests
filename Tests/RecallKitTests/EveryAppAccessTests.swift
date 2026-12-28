import Foundation
import Testing

@testable import RecallKit

private func readsOnlyChosen(
    trusted: [Bool] = [true, true],
    refused: Bool = true,
    known: Set<String> = [EveryAppAccess.keyName, EveryAppAccess.everyAppName],
    allowed: Set<String>,
    asked: inout [[String: String]]
) -> Bool {
    var questions: [[String: String]] = []
    var trusted = trusted
    defer { asked = questions }
    return EveryAppAccess.readsOnlyChosenApps(
        isTrusted: { trusted.removeFirst() },
        symbol: { known.contains($0) ? $0 as CFString : nil },
        ask: {
            let question = $0 as? [String: String] ?? [:]
            questions.append(question)
            return question.values.contains(where: allowed.contains)
        },
        isRefused: { refused }
    )
}

@Test func withoutAnAnswerFromMacOSNobodyIsToldAboutChosenApps() {
    var asked: [[String: String]] = []
    for known in [[], [EveryAppAccess.keyName], [EveryAppAccess.everyAppName]] as [Set<String>] {
        #expect(!readsOnlyChosen(known: known, allowed: [], asked: &asked))
        #expect(asked.isEmpty)
    }
    #expect(!readsOnlyChosen(trusted: [false], allowed: [], asked: &asked))
    #expect(asked.isEmpty)
}

@Test func onlyRefusalsAllAroundMeanChosenApps() {
    var asked: [[String: String]] = []
    let everyApp = EveryAppAccess.everyAppName
    let other = EveryAppAccess.unlikelyChoice
    #expect(!readsOnlyChosen(allowed: [everyApp, other], asked: &asked))
    #expect(!readsOnlyChosen(allowed: [other], asked: &asked))
    #expect(readsOnlyChosen(allowed: ["com.apple.TextEdit"], asked: &asked))
    #expect(!readsOnlyChosen(trusted: [true, false], allowed: [], asked: &asked))
    #expect(!readsOnlyChosen(refused: false, allowed: [], asked: &asked))
    #expect(asked == [everyApp, other].map { [EveryAppAccess.keyName: $0] })
}

@MainActor
@Test func theMenuAsksMacOSOnlyNowAndThen() {
    var answers = [true, false]
    let watch = ChosenAppsWatch(interval: 10) { answers.removeFirst() }
    #expect(watch.current(at: 100) && watch.current(at: 109))
    #expect(answers.count == 1)
    #expect(!watch.current(at: 110) && !watch.current(at: 119))
}

@Test func accessToSomeAppsStillCountsAsAccess() throws {
    let some = PermissionReport(
        accessibility: .granted,
        screenRecording: .granted,
        microphone: .granted,
        readsOnlyChosenApps: true
    )
    #expect(some.state(of: .accessibility) == .granted && some.missing.isEmpty)
    #expect(some.isPartial(.accessibility))
    #expect(!some.isPartial(.screenRecording) && !some.isPartial(.microphone))

    var none = some
    none.accessibility = .denied
    #expect(!none.isPartial(.accessibility))
    let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(some))
    #expect((saved as? [String: String])?.count == 3)
}

@Test func onlyAClearYesCountsAsAccessToEveryApp() {
    let names = { (name: String) -> CFString? in name as CFString }
    #expect(EveryAppAccess.surelyReadsEveryApp(symbol: { _ in nil }, ask: { _ in false }))
    #expect(!EveryAppAccess.surelyReadsEveryApp(symbol: names, ask: { _ in false }))
    #expect(
        EveryAppAccess.surelyReadsEveryApp(symbol: names) { options in
            let asked = (options as NSDictionary)[EveryAppAccess.keyName] as? String
            return asked == EveryAppAccess.everyAppName
        }
    )
}
