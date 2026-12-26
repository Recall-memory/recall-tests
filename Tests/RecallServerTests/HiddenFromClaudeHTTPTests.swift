import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private let hidingSafari = ShareFilter(bundleIDs: ["com.apple.Safari"])

private func screenSnippets(_ json: [String: Any]?) throws -> [String] {
    let results = try #require(json?["results"] as? [[String: Any]])
    return results.filter { $0["kind"] as? String == "screen" }
        .compactMap { $0["snippet"] as? String }
}

private func pageToken(_ test: TestServer) async throws -> String {
    let fragment = try #require(try test.server.searchPageURL()?.fragment)
    let ticket = String(fragment.dropFirst("ticket=".count))
    let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
    let (status, json) = try await test.send("/v1/ui/session", method: "POST", body: body)
    #expect(status == 200)
    return try #require(json?["token"] as? String)
}

@Test func theServerTokenSearchLeavesOutAHiddenApp() async throws {
    let test = try await TestServer.start(claudeHidden: hidingSafari)
    defer { test.stop() }

    let (status, json) = try await test.get("/v1/search?q=budget")

    #expect(status == 200)
    #expect(try screenSnippets(json).isEmpty)
}

@Test func theSearchPageStillFindsAHiddenApp() async throws {
    let test = try await TestServer.start(claudeHidden: hidingSafari)
    defer { test.stop() }
    let token = try await pageToken(test)

    let (status, json) = try await test.send("/v1/search?q=budget", token: token)

    #expect(status == 200)
    #expect(try screenSnippets(json) == ["quarterly **budget** review numbers"])
}

@Test func mcpOverHTTPLeavesOutAHiddenApp() async throws {
    let test = try await TestServer.start(claudeHidden: hidingSafari)
    defer { test.stop() }
    let call =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","#
        + #""params":{"name":"get_current_context","arguments":{}}}"#
    let message = Data(call.utf8)

    let reply = try await test.fetch("/mcp", method: "POST", token: test.token, body: message)

    let text = String(decoding: reply.body, as: UTF8.self)
    #expect(reply.status == 200)
    #expect(text.contains("Groceries"))
    #expect(!text.contains("Budget sheet"))
}

private func seedFrames(_ test: TestServer) throws -> [Int64] {
    let segment = try test.database.video.insertSegment(
        VideoSegment(
            displayID: 1,
            file: "media/video/day/hidden.mov.enc",
            startedAt: test.now.addingTimeInterval(-1_800),
            endedAt: test.now,
            bytes: 1_000,
            width: 1_920,
            height: 1_080
        )
    )
    let segmentID = try #require(segment.id)
    let moments = try test.database.moments.moments(rowIDs: Array(1...10))
    let apps = [("com.apple.Safari", -1_199.0), ("com.apple.Notes", -599.0), ("none", -300.0)]
    return try apps.map { bundleID, offset in
        let rowID = moments.first { $0.value.bundleID == bundleID }?.key
        let frame = try test.database.video.insertFrame(
            FrameRecord(
                capturedAt: test.now.addingTimeInterval(offset),
                displayID: 1,
                videoSegmentID: segmentID,
                offsetMilliseconds: Int((offset + 1_800) * 1_000),
                momentRowID: rowID
            )
        )
        return try #require(frame.id)
    }
}

private func frameIDs(_ json: [String: Any]?) throws -> [Int64] {
    let frames = try #require(json?["frames"] as? [[String: Any]])
    return frames.compactMap { ($0["id"] as? NSNumber)?.int64Value }
}

@Test func theServerTokenFramesLeaveOutAHiddenApp() async throws {
    let test = try await TestServer.start(claudeHidden: hidingSafari)
    defer { test.stop() }
    let ids = try seedFrames(test)

    let (status, json) = try await test.get("/v1/frames")
    let image = try await test.fetch("/v1/frame?id=\(ids[0])", token: test.token)

    #expect(status == 200)
    #expect(try frameIDs(json) == [ids[1]])
    #expect(image.status == 404)
}

@Test func theSearchPageStillListsAHiddenAppsFrames() async throws {
    let test = try await TestServer.start(claudeHidden: hidingSafari)
    defer { test.stop() }
    let ids = try seedFrames(test)
    let token = try await pageToken(test)

    let (status, json) = try await test.send("/v1/frames", token: token)

    #expect(status == 200)
    #expect(try frameIDs(json) == ids)
}

@Test func noHiddenAppsListsEveryFrame() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let ids = try seedFrames(test)

    let (status, json) = try await test.get("/v1/frames")

    #expect(status == 200)
    #expect(try frameIDs(json) == ids)
}

@Test func runningServerReloadsHiddenAppsForFramesAndSearch() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let ids = try seedFrames(test)
    let token = try await pageToken(test)
    let config = test.folder.appendingPathComponent(UserSettings.fileName)
    let hidden = Data(#"{"claudeHiddenBundleIDs":["com.apple.Safari"]}"#.utf8)
    try hidden.write(to: config, options: .atomic)
    let (_, frames) = try await test.get("/v1/frames")
    #expect(try frameIDs(frames) == [ids[1]])
    let (_, search) = try await test.get("/v1/search?q=budget")
    #expect(try screenSnippets(search).isEmpty)
    let (_, personal) = try await test.send("/v1/frames", token: token)
    #expect(try frameIDs(personal) == ids)
    for invalid in ["{", #"{"captureIntervalSeconds":0}"#] {
        try Data(invalid.utf8).write(to: config, options: .atomic)
        let (status, _) = try await test.get("/v1/frames")
        #expect(status == 500)
        try FileManager.default.removeItem(at: config)
        let (refused, _) = try await test.get("/v1/frames")
        #expect(refused == 500)
    }
    try Data("{".utf8).write(to: config, options: .atomic)
    let (pauseStatus, _) = try await test.send(
        "/v1/control",
        method: "POST",
        token: test.token,
        body: Data(#"{"paused":true}"#.utf8)
    )
    #expect(pauseStatus == 200)
    #expect(try test.queries.recordingControl.read().paused)
    try Data("{}".utf8).write(to: config, options: .atomic)
    let (_, restored) = try await test.get("/v1/frames")
    #expect(try frameIDs(restored) == ids)
}

@Test func hidingASiteBlocksCachedFramesForTheServerButNotTheSearchPage() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let start = test.now.addingTimeInterval(-1_100)
    for second in stride(from: 0.0, to: 8, by: 2) {
        try test.database.moments.insert(
            Moment(
                timestamp: start + second,
                appName: "Safari",
                bundleID: "com.apple.Safari",
                windowTitle: "Budget sheet",
                url: "https://example.com/budget",
                text: "budget row \(Int(second))",
                source: .accessibility
            )
        )
    }
    let times = await test.seedVideo(start: start)
    try #require(times.count == 4)
    let page = try await pageToken(test)
    let config = test.folder.appendingPathComponent(UserSettings.fileName)
    try Data(#"{"claudeHiddenHosts":["other.example"]}"#.utf8).write(to: config, options: .atomic)
    let (_, initial) = try await test.get("/v1/frames")
    let ids = try frameIDs(initial)
    try #require(ids.count == 4)
    let byID = "/v1/frame?id=\(ids[0])"
    let byTime = "/v1/frame?at=\(ISO8601DateFormatter().string(from: start))"
    let original = try await test.fetch(byID, token: test.token)
    try #require(original.status == 200)
    try #require(original.headers["content-type"] == "image/jpeg")
    let nearest = try await test.fetch(byTime, token: test.token)
    try #require(nearest.status == 200)
    try #require(nearest.headers["x-recall-frame-id"] == "\(ids[0])")

    try Data(#"{"claudeHiddenHosts":["example.com"]}"#.utf8).write(to: config, options: .atomic)
    let (status, hidden) = try await test.get("/v1/frames")
    #expect(status == 200)
    #expect(try frameIDs(hidden).isEmpty)
    for path in [byID, byTime] {
        let shared = try await test.fetch(path, token: test.token)
        #expect(shared.status == 404)
        #expect(shared.headers["x-recall-frame-id"] == nil)
        let personal = try await test.fetch(path, token: page)
        #expect(personal.status == 200)
        #expect(personal.headers["x-recall-frame-id"] == "\(ids[0])")
        #expect(personal.body == original.body)
    }
    try Data("{}".utf8).write(to: config, options: .atomic)
    let restored = try await test.fetch(byID, token: test.token)
    #expect(restored.status == 200)
    #expect(restored.body == original.body)
    await test.queries.frameCache.clear()
}

@Test func runningMCPReloadsHiddenAppsBetweenRequests() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let mcp = MCPServer(queries: test.queries)
    let config = test.folder.appendingPathComponent(UserSettings.fileName)
    let call =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","#
        + #""params":{"name":"get_current_context","arguments":{}}}"#
    for (settings, visible) in [
        ("{}", true), (#"{"claudeHiddenBundleIDs":["com.apple.Safari"]}"#, false), ("{}", true),
    ] {
        try Data(settings.utf8).write(to: config, options: .atomic)
        let reply = await mcp.handle(Data(call.utf8))
        let text = String(decoding: try #require(reply), as: UTF8.self)
        #expect(text.contains("Groceries"))
        #expect(text.contains("Budget sheet") == visible)
        if !visible {
            try Data(#"{"captureIntervalSeconds":0}"#.utf8).write(to: config, options: .atomic)
            let failed = await mcp.handle(Data(call.utf8))
            let message = String(decoding: try #require(failed), as: UTF8.self)
            #expect(message.contains("Cannot read the sharing settings."))
            #expect(!message.contains("Budget sheet"))
            try FileManager.default.removeItem(at: config)
            let refused = await mcp.handle(Data(call.utf8))
            let note = String(decoding: try #require(refused), as: UTF8.self)
            #expect(note.contains("settings file is missing"))
            #expect(!note.contains("Groceries") && !note.contains("Budget sheet"))
        }
    }
}

@Test func synchronousMCPRepliesMatchTheHandlerAndReloadSharingSettings() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let mcp = MCPServer(queries: test.queries)
    let config = test.folder.appendingPathComponent(UserSettings.fileName)
    let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"prompts/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"prompts/get","params":{"name":"standup"}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"resources/list"}"#,
        #"{"jsonrpc":"2.0","id":5,"method":"ping"}"#,
        #"{"jsonrpc":"2.0","id":6,"method":"nothing/here"}"#,
        #"{"jsonrpc":"2.0","method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":7}"#,
        "not json",
    ]
    for settings in ["{}", #"{"captureIntervalSeconds":0}"#, "{}"] {
        try Data(settings.utf8).write(to: config, options: .atomic)
        for request in requests {
            let data = Data(request.utf8)
            let handled = await mcp.handle(data)
            #expect(mcp.handleSynchronously(data) == handled, "\(request) with \(settings)")
        }
    }
    let list = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
    let listed = String(decoding: try #require(mcp.handleSynchronously(list)), as: UTF8.self)
    #expect(listed.contains(#""tools":[{"#))
    try Data(#"{"captureIntervalSeconds":0}"#.utf8).write(to: config, options: .atomic)
    let failed = String(decoding: try #require(mcp.handleSynchronously(list)), as: UTF8.self)
    #expect(failed.contains("Cannot read the sharing settings."))
    #expect(!failed.contains(#""tools""#))
    try Data("{}".utf8).write(to: config, options: .atomic)
    let call =
        #"{"jsonrpc":"2.0","id":8,"method":"tools/call","#
        + #""params":{"name":"get_current_context","arguments":{}}}"#
    let deferred = try #require(mcp.handleSynchronously(Data(call.utf8)))
    let text = String(decoding: deferred, as: UTF8.self)
    #expect(text.contains("needs an asynchronous reply"))
    #expect(!text.contains("Groceries"))
}

@Test func repeatedContextCopiesStopWhenSettingsDisappear() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let sharing = ClaudeSharing()
    let config = test.folder.appendingPathComponent(UserSettings.fileName)
    try Data(#"{"claudeHiddenBundleIDs":["com.apple.Safari"]}"#.utf8)
        .write(to: config, options: .atomic)
    let queries = RecallQueries(
        database: test.database,
        searcher: test.queries.searcher,
        control: test.queries.recordingControl,
        dataDirectory: test.folder
    )
    let filtered = try queries.refreshingClaudeFilter(using: sharing)
    let note = try filtered.currentContext(QueryParameters([:]))
    #expect(!note.contains("Budget sheet"))
    #expect(note.contains("Groceries"))
    try FileManager.default.removeItem(at: config)
    #expect(throws: APIError.self) { try queries.refreshingClaudeFilter(using: sharing) }
}

@Test func aReaderWithoutSettingsKeepsItsRulesAndHidesRecallWindows() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let copy = Moment(
        timestamp: Date(),
        appName: OwnApp.name,
        bundleID: OwnApp.bundleID,
        windowTitle: "Quick Search",
        text: "shown words",
        source: .accessibility,
        updatedAt: Date()
    )
    try test.database.moments.insert(copy)
    let row = try #require(try test.database.moments.rowID(for: copy.id))
    var launched = ShareFilter(bundleIDs: ["com.apple.Safari"])
    launched.windowCopies = WindowCopyRange(after: row - 1, through: row, newest: copy.id)
    let database = test.database.hiding(launched)
    #expect(try database.moments.rowID(for: copy.id) == row)
    let queries = RecallQueries(
        database: database,
        searcher: ServiceSearch(database: database, engine: nil),
        control: test.queries.recordingControl,
        dataDirectory: test.folder
    )
    try? FileManager.default.removeItem(
        at: test.folder.appendingPathComponent(UserSettings.fileName)
    )
    let shared = try queries.refreshingClaudeFilter().database.moments
        .moments(from: .distantPast, to: .distantFuture)
    #expect(
        !shared.contains { $0.bundleID == OwnApp.bundleID || $0.bundleID == "com.apple.Safari" }
    )
    #expect(!shared.isEmpty)
}

@Test(arguments: [false, true])
func timedHideReloadsAllExistingReaders(removedEarly: Bool) async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let browser = "com.apple.Safari"
    let ids = try seedFrames(test)
    let personal = try await pageToken(test)
    let standalone = RecallQueries(
        database: test.database,
        searcher: test.queries.searcher,
        control: test.queries.recordingControl,
        dataDirectory: test.folder
    )
    let mcp = MCPServer(queries: standalone)
    let sharing = ClaudeSharing()
    let call = Data(
        (#"{"jsonrpc":"2.0","id":1,"method":"tools/call","#
            + #""params":{"name":"get_current_context","arguments":{}}}"#).utf8
    )
    func removeRule(at time: Date) throws {
        let filter = try ConfigFile.load(dataDirectory: test.folder).claudeHidden
        let rule = try #require(filter.activeAppHides(now: time).first)
        try ConfigFile.setAppHide(
            browser,
            duration: nil,
            dataDirectory: test.folder,
            latest: LatestRecord(before: .distantFuture, time: nil),
            now: time,
            replacing: rule
        )
    }
    func verify(_ hidden: Bool, protectNew: Bool = false) async throws {
        let reply = await mcp.handle(call)
        let direct = String(decoding: try #require(reply), as: UTF8.self)
        let wire = try await test.fetch("/mcp", method: "POST", token: test.token, body: call)
        let http = String(decoding: wire.body, as: UTF8.self)
        let copied = try test.queries.refreshingClaudeFilter(using: sharing).currentContext(
            QueryParameters([:])
        )
        for value in [direct, http, copied] {
            #expect(value.contains("Budget sheet") == !hidden)
            #expect(value.contains("Groceries"))
            if hidden { #expect(value.contains("Trip notebook") == !protectNew) }
        }
        let (status, frames) = try await test.get("/v1/frames")
        #expect(status == 200)
        #expect(try frameIDs(frames) == (hidden ? [ids[1]] : ids))
        let (_, localFrames) = try await test.send("/v1/frames", token: personal)
        #expect(try frameIDs(localFrames) == ids)
        let (_, result) = try await test.get("/v1/search?q=budget")
        #expect(try screenSnippets(result).isEmpty == hidden)
        let (_, local) = try await test.send("/v1/search?q=budget", token: personal)
        #expect(try !screenSnippets(local).isEmpty)
        if hidden {
            let (_, between) = try await test.get("/v1/search?q=harbor")
            #expect(try screenSnippets(between).isEmpty == (!removedEarly || protectNew))
            let shot = try await test.fetch("/v1/frame?id=\(ids[0])", token: test.token)
            #expect(shot.status == 404)
        }
    }
    try await verify(false)
    let start = test.now.addingTimeInterval(-1300)
    try ConfigFile.setAppHide(
        browser,
        duration: .fifteenMinutes,
        dataDirectory: test.folder,
        now: start
    )
    if removedEarly {
        try removeRule(at: test.now.addingTimeInterval(-450))
    }
    try test.database.moments.insert(
        Moment(
            timestamp: test.now.addingTimeInterval(-590),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "Groceries",
            text: "milk eggs bread and butter",
            source: .accessibility
        )
    )
    for (age, title, text) in [
        (425.0, "Ferry schedule", "harbor timetable"), (100.0, "Trip notebook", "itinerary sketch"),
    ] {
        try test.database.moments.insert(
            Moment(
                timestamp: test.now.addingTimeInterval(-age),
                appName: "Safari",
                bundleID: browser,
                windowTitle: title,
                text: text,
                source: .accessibility
            )
        )
    }
    try await verify(true)
    try ConfigFile.setAppHide(browser, duration: .always, dataDirectory: test.folder, now: test.now)
    try await verify(true, protectNew: true)
    try removeRule(at: test.now.addingTimeInterval(1))
    try await verify(true)
    try FileManager.default.removeItem(
        at: test.folder.appendingPathComponent(UserSettings.fileName)
    )
    #expect(try await test.get("/v1/frames").0 == 500)
    #expect(throws: APIError.self) { try standalone.refreshingClaudeFilter(using: sharing) }
    let refused = String(decoding: try #require(await mcp.handle(call)), as: UTF8.self)
    #expect(refused.contains("settings file is missing"))
}
