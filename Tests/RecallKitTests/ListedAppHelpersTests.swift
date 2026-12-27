import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallKit
@testable import RecallScreen

private let settings: [String?] = [
    nil,
    #"{"excludedBundleIDs":["com.example.Mine","com.google.Chrome"]}"#,
    #"{"claudeHiddenBundleIDs":["com.apple.Passwords"]}"#,
]

private func loaded(_ json: String?) throws -> ExclusionList {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-app-helpers-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    if let json { try Data(json.utf8).write(to: ConfigFile.url(in: folder)) }
    return try ConfigFile.load(dataDirectory: folder).exclusions
}

private func savesText(of bundleID: String, url: String? = nil, with list: ExclusionList) throws
    -> Bool
{
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-app-helpers-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider([
            makeSnapshot("Orchard plan", bundleID: bundleID, title: "Orchard", url: url)
        ]),
        store: store,
        exclusions: list
    )
    try pipeline.captureOnce()
    try pipeline.finishHeld()
    return try !store.search("orchard").isEmpty
}

@Test(arguments: settings)
func textOfAListedAppsHelperIsNotSaved(json: String?) throws {
    let list = try loaded(json)
    #expect(try !savesText(of: "com.apple.Passwords", with: list))
    #expect(try !savesText(of: "com.apple.Passwords.MenuBarExtra", with: list))
    #expect(try !savesText(of: "COM.APPLE.PASSWORDS.menubarextra", with: list))
    #expect(try savesText(of: "com.apple.PasswordsNotes", with: list))
}

@Test func excludingAnAppOfOnesOwnKeepsTheTextOfItsRelatives() throws {
    let page = "https://orchard.example/plan"
    let list = try loaded(settings[1])
    #expect(try !savesText(of: "com.google.Chrome", url: page, with: list))
    #expect(try savesText(of: "com.google.Chrome.canary", url: page, with: list))
    #expect(try !savesText(of: "com.example.Mine", with: list))
    #expect(try savesText(of: "com.example.Mine.helper", with: list))
}
