import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallKit
@testable import RecallServer

private func pageToken(_ test: TestServer) async throws -> String {
    let fragment = try #require(try test.server.searchPageURL()?.fragment)
    let ticket = String(fragment.dropFirst("ticket=".count))
    let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
    let (status, json) = try await test.send("/v1/ui/session", method: "POST", body: body)
    #expect(status == 200)
    return try #require(json?["token"] as? String)
}

@Test func theServerAnswersNoAIAppWhileTheSettingsFileIsMissing() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let file = test.folder.appendingPathComponent(UserSettings.fileName)
    let settings = Data(#"{"claudeHiddenBundleIDs":["com.apple.Safari"]}"#.utf8)
    let token = try await pageToken(test)
    #expect(try await test.get("/v1/frames").0 == 200)
    try settings.write(to: file, options: .atomic)
    try SettingsFileMark.keep(in: test.folder)
    for asksFirst in [false, true] {
        if asksFirst { #expect(try await test.get("/v1/frames").0 == 200) }
        try FileManager.default.removeItem(at: file)
        #expect(try await test.get("/v1/frames").0 == 500)
        #expect(try await test.get("/v1/search?q=budget").0 == 500)
        let refused = #expect(throws: APIError.self) {
            try test.queries.contextToCopy(using: ClaudeSharing())
        }
        #expect(refused?.message.contains("Don't create or change the file.") == true)
        #expect(refused?.message.contains("config.json") == false)
        #expect(try await test.send("/v1/frames", token: token).0 == 200)
        try settings.write(to: file, options: .atomic)
        #expect(try await test.get("/v1/frames").0 == 200)
    }
}
