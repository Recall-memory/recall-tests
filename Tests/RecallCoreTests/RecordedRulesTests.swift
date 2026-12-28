import Foundation
import RecallCore
import Testing

private func list(_ hosts: [String], privateWindows: Bool = false) -> ExclusionList {
    var list = ExclusionList(bundleIDs: [], hosts: hosts, privateWindowMarkers: ["Private"])
    list.recordsPrivateWindows = privateWindows
    return list
}

private func covers(_ recorded: [String], _ now: [String]) throws -> Bool {
    let rules = try #require(RecordedRules(list(recorded), checks: ["one"]))
    return rules.leftOutSites(of: list(now))
}

@Test(
    arguments: [
        ([], []), (["clinic.example"], []), (["clinic.example"], ["clinic.example"]),
        (["clinic.example", "bank.example"], ["bank.example"]),
        (["clinic.example"], ["my.clinic.example", "a.b.clinic.example"]),
        (["https://Clinic.example/visit?a=1"], ["clinic.example"]),
        (["clinic.example"], ["*.clinic.example/visit", " CLINIC.example. "]), ([""], ["", " "]),
    ] as [([String], [String])]
)
func whatWasLeftOutThenIsKnownLater(recorded: [String], now: [String]) throws {
    #expect(try covers(recorded, now))
}

@Test(
    arguments: [
        ([], ["clinic.example"]), (["bank.example"], ["bank.example", "clinic.example"]),
        (["my.clinic.example"], ["clinic.example"]), (["clinic.example"], ["example"]),
        (["clinic.example"], ["myclinic.example"]), (["clinic.example"], ["clinic.example.net"]),
    ] as [([String], [String])]
)
func aNewOrWiderSiteWasNotLeftOutThen(recorded: [String], now: [String]) throws {
    #expect(try !covers(recorded, now))
}

@Test func privateWindowsAndTheWayOfCheckingCountToo() throws {
    let now = list([])
    let open = try #require(RecordedRules(list([], privateWindows: true), checks: ["one"]))
    #expect(!open.leftOutPrivateWindows(as: now, checks: ["one"]))
    let rules = try #require(RecordedRules(now, checks: ["one", "two"]))
    #expect(rules.leftOutPrivateWindows(as: now, checks: ["one", "two"]))
    #expect(!rules.leftOutPrivateWindows(as: now, checks: ["one"]))
    #expect(!rules.leftOutPrivateWindows(as: now, checks: ["onetwo"]))
    var marked = now
    marked.privateWindowMarkers.append("Hidden")
    #expect(!rules.leftOutPrivateWindows(as: marked, checks: ["one", "two"]))
}

@Test func theMarksNameNoSiteAndDifferBetweenRecordings() throws {
    let sites = list(["clinic.example"])
    let one = try #require(RecordedRules(sites, checks: ["one"]))
    let two = try #require(RecordedRules(sites, checks: ["one"]))
    #expect(one != two)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for rules in [one, two] {
        let data = try encoder.encode(rules)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("clinic") && !text.contains("example"))
        #expect(try JSONDecoder().decode(RecordedRules.self, from: data) == rules)
    }
}

@Test func aVeryLongListMakesNoClaim() {
    let many = (0...2_000).map { "site\($0).example" }
    #expect(RecordedRules(list(many), checks: []) == nil)
    #expect(RecordedRules(list(Array(many.dropLast())), checks: []) != nil)
}
