import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private struct EmptiedRig {
    let test: TestServer
    let frames: [Int64]

    init(settings: String) async throws {
        let test = try await TestServer.start()
        try Data(settings.utf8).write(
            to: test.folder.appendingPathComponent(UserSettings.fileName),
            options: .atomic
        )
        let start = test.now.addingTimeInterval(-400)
        let page = Moment(
            timestamp: start,
            appName: "Vaultlike",
            bundleID: "com.example.Vaultlike",
            windowTitle: "Orchid ledger",
            url: "https://orchid.example/ledger",
            text: "orchid ledger numbers",
            source: .accessibility
        )
        try test.database.moments.insert(page)
        for second in stride(from: 0.0, through: 400, by: 10) {
            test.database.moments.frontPages.saw(page.id, at: start + second)
        }
        try #require(await test.seedVideo(start: start).count == 4)
        let frames = try test.database.video.frames(from: start, to: test.now).compactMap(\.id)
        try #require(frames.count == 4)
        self.test = test
        self.frames = frames
    }

    func delete() throws {
        let report = try RecentDeleter(
            database: test.database,
            mediaFolder: MediaFolder(dataDirectory: test.folder)
        ).delete(from: test.now.addingTimeInterval(-60), to: .distantFuture)
        #expect(report.records.moments == 1)
        #expect(try test.database.video.frames(from: .distantPast, to: .distantFuture).count == 4)
    }

    func answers() async throws -> [String: String] {
        let at = ISO8601DateFormatter().string(from: test.now.addingTimeInterval(-300))
        let paths = [
            "/v1/timeline", "/v1/search?q=Vaultlike", "/v1/search?q=orchid",
            "/v1/digest?date=today",
            "/v1/apps", "/v1/activity", "/v1/context?at=\(at)", "/v1/frames", "/v1/transcript",
            "/v1/searches",
        ]
        var answers: [String: String] = [:]
        for path in paths {
            let reply = try await test.fetch(path, token: test.token)
            answers[path] = String(decoding: reply.body, as: UTF8.self)
        }
        let tools = [
            "get_timeline", "get_recent_activity", "get_current_context", "get_transcript",
            "get_web_searches", "get_recent_errors", "get_open_threads",
        ]
        for tool in tools {
            let call =
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":""# + tool
                + #"","arguments":{}}}"#
            let reply = try await test.fetch(
                "/mcp",
                method: "POST",
                token: test.token,
                body: Data(call.utf8)
            )
            answers[tool] = String(decoding: reply.body, as: UTF8.self)
        }
        return answers
    }
}

private let settings = [
    "{}", #"{"claudeHiddenBundleIDs":["com.example.Another"]}"#,
    #"{"claudeHiddenHosts":["orchid.example"]}"#,
    #"{"claudeHiddenBundleIDs":["com.example.Vaultlike"]}"#,
]

@Test(arguments: settings)
func noRouteToAnAIAppShowsAnEmptiedPageOrItsPictures(settings: String) async throws {
    let rig = try await EmptiedRig(settings: settings)
    defer { rig.test.stop() }
    if settings == "{}" {
        let before = try await rig.answers()
        for route in ["/v1/timeline", "/v1/apps", "/v1/activity", "get_timeline"] {
            #expect(before[route]?.contains("Vaultlike") == true, "\(route)")
        }
        let first = try #require(rig.frames.first)
        let image = try await rig.test.fetch("/v1/frame?id=\(first)", token: rig.test.token)
        #expect(image.status == 200)
        await rig.test.queries.frameCache.clear()
    }

    try rig.delete()

    for (route, answer) in try await rig.answers() {
        #expect(!answer.isEmpty, "\(route)")
        #expect(!answer.contains("Vaultlike"), "\(route)")
        #expect(!answer.lowercased().contains("orchid"), "\(route)")
    }
    let (_, json) = try await rig.test.get("/v1/frames")
    #expect((json?["frames"] as? [Any])?.isEmpty == true)
    let at = ISO8601DateFormatter().string(from: rig.test.now.addingTimeInterval(-398))
    for path in rig.frames.map({ "/v1/frame?id=\($0)" }) + ["/v1/frame?at=\(at)"] {
        let reply = try await rig.test.fetch(path, token: rig.test.token)
        #expect(reply.status == 404, "\(path)")
    }
}

@Test func onePictureOfAnEmptiedPageCannotBeSharedOnRequest() async throws {
    let rig = try await EmptiedRig(settings: "{}")
    defer { rig.test.stop() }
    let origin = TestOrigin()
    let surface = VisualSurface.witnessed(
        bundleIDs: ["com.example.Vaultlike"],
        browserWindows: 0,
        rules: VisualFixture.standard
    )
    origin.fallback.update { $0 = surface }
    let frame = try #require(rig.frames.first)
    if case .failure(let reason) = await rig.test.queries.visualPreview(
        frameID: frame,
        origin: origin
    ) {
        Issue.record("The picture was already refused before the delete: \(reason)")
    }

    try rig.delete()

    for id in rig.frames {
        switch await rig.test.queries.visualPreview(frameID: id, origin: origin) {
        case .success: Issue.record("A picture of an emptied page was shared")
        case .failure(let reason): #expect(reason == .deleted || reason == .hidden)
        }
    }
}
