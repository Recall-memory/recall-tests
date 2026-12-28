import Foundation
import RecallCore
import RecallEmbeddings
@testable import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private let vault = "com.example.Vault"
private let clinic = "https://clinic.example/visit"
private let recordsPrivate = #"{"recordPrivateWindows":true}"#

struct ExcludedPage: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let settings: String
    var bundleID = VisualFixture.bundleID
    var title = "Canvas"
    var url: String?

    func moment(at time: Date, until seen: Date? = nil) -> Moment {
        var moment = VisualFixture.moment(at: time, until: seen, bundleID: bundleID, title: title)
        moment.url = url
        return moment
    }

    static let all = [
        ExcludedPage(
            testDescription: "app",
            settings: #"{"excludedBundleIDs":["com.example.Vault"]}"#,
            bundleID: vault
        ),
        ExcludedPage(
            testDescription: "site",
            settings: #"{"excludedHosts":["clinic.example"]}"#,
            bundleID: "com.apple.Safari",
            url: clinic
        ),
        ExcludedPage(
            testDescription: "private window",
            settings: "{}",
            bundleID: "com.apple.Safari",
            title: "Start Page — Private Browsing",
            url: "https://garden.example/"
        ),
        ExcludedPage(
            testDescription: "browser that is always private",
            settings: "{}",
            bundleID: "org.torproject.torbrowser",
            url: "https://garden.example/"
        ),
    ]
}

private struct Rig {
    let fixture: VisualFixture
    let queries: RecallQueries
    let server: HTTPServer
    let port: UInt16
    let token: String

    static func start(
        exclusions: LiveExclusions? = nil,
        displays: [UInt32] = [1],
        whenOpened: (@Sendable (URL) -> Void)? = nil,
        moments: @escaping (Date) -> [Moment]
    ) async throws -> Rig {
        let fixture = try await VisualFixture.make(displays: displays, moments: moments)
        try #require(fixture.frames.count == 4 * displays.count)
        let folder = fixture.folder
        let queries = RecallQueries(
            database: fixture.database,
            searcher: ServiceSearch(database: fixture.database, engine: nil),
            control: RecordingControl(dataDirectory: fixture.folder),
            dataDirectory: fixture.folder,
            mediaFiles: VisualFixture.media(folder, fixture.mediaKey) { whenOpened?(folder) },
            exclusions: exclusions
        )
        let server = HTTPServer(
            queries: queries,
            dataDirectory: fixture.folder,
            claudeHidden: ShareFilter()
        )
        let port = try await server.start(port: 0)
        let token = try ServerToken(dataDirectory: fixture.folder).loadOrCreate()
        return Rig(fixture: fixture, queries: queries, server: server, port: port, token: token)
    }

    static func ordinary(_ start: Date) -> [Moment] {
        [VisualFixture.moment(at: start - 1, until: start + 9)]
    }

    static func afterAStillPage(_ start: Date) -> [Moment] {
        [
            ExcludedPage.all[0].moment(at: start - 60),
            VisualFixture.moment(at: start + 1.5, until: start + 9),
        ]
    }

    func stop() {
        server.stop()
        fixture.remove()
    }

    func get(_ path: String, token: String? = nil) async throws -> (HTTPURLResponse, Data) {
        var request = URLRequest(
            url: try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
        )
        request.timeoutInterval = 300
        request.setValue("Bearer \(token ?? self.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return (try #require(response as? HTTPURLResponse), data)
    }

    func stamp(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: fixture.start + seconds)
    }

    func listed(limit: Int = 300, token: String? = nil) async throws -> (ids: [Int], more: Bool) {
        let path = "/v1/frames?since=\(stamp(-5))&until=\(stamp(30))&limit=\(limit)"
        let (response, body) = try await get(path, token: token)
        try #require(response.statusCode == 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = try decoder.decode(FrameList.self, from: body)
        return (try list.frames.map { try index(of: $0.id) }, list.hasMore)
    }

    func byID(token: String? = nil) async throws -> [Int] {
        var shown: [Int] = []
        for (place, frame) in fixture.frames.enumerated() {
            let id = try #require(frame.id)
            let (response, _) = try await get("/v1/frame?id=\(id)", token: token)
            if response.statusCode == 200 { shown.append(place) }
        }
        return shown
    }

    func nearest(_ seconds: TimeInterval) async throws -> Int? {
        let (response, _) = try await get("/v1/frame?at=\(stamp(seconds))")
        guard response.statusCode == 200 else { return nil }
        let id = try #require(response.value(forHTTPHeaderField: "X-Recall-Frame-Id"))
        return try index(of: try #require(Int64(id)))
    }

    private func index(of id: Int64) throws -> Int {
        try #require(fixture.frames.firstIndex { $0.id == id })
    }

    func expectShared(_ shown: [Int], sourceLocation: SourceLocation = #_sourceLocation)
        async throws
    {
        #expect(try await listed().ids == shown, sourceLocation: sourceLocation)
        #expect(try await byID() == shown, sourceLocation: sourceLocation)
    }

    func expectNoAnswer(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let ids = try fixture.frames.map { try #require($0.id) }
        let paths =
            ["/v1/frames", "/v1/frame?at=\(stamp(2))"] + ids.map { "/v1/frame?id=\($0)" }
        for path in paths {
            #expect(try await get(path).0.statusCode == 500, sourceLocation: sourceLocation)
        }
    }

    func loseSettings() throws {
        let file = fixture.folder.appendingPathComponent(UserSettings.fileName)
        try FileManager.default.removeItem(at: file)
    }

    func pageToken() async throws -> String {
        let ticket = try #require(try server.searchPageURL()?.fragment).dropFirst("ticket=".count)
        var request = URLRequest(
            url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/ui/session"))
        )
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["ticket": String(ticket)])
        let (data, _) = try await URLSession(configuration: .ephemeral).data(for: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try #require(json?["token"] as? String)
    }

    func damageLists() throws {
        let lists = fixture.folder.appendingPathComponent("coverage")
        let files = try FileManager.default.subpathsOfDirectory(atPath: lists.path)
            .map(lists.appendingPathComponent).filter { !$0.hasDirectoryPath }
        try #require(!files.isEmpty)
        for file in files { try Data("damaged".utf8).write(to: file) }
    }

    func rewriteLists(_ change: (inout [String: Any]) -> Void) throws -> () throws -> Void {
        let main = try VisualFixture.media(fixture.folder, fixture.mediaKey).store()
        let store = try CoverageStore(main: main).sealed
        let lists = fixture.folder.appendingPathComponent("coverage")
        let paths = try FileManager.default.subpathsOfDirectory(atPath: lists.path)
            .filter { $0.hasSuffix(".enc") }
        try #require(!paths.isEmpty)
        var before: [URL: Data] = [:]
        for path in paths {
            let file = lists.appendingPathComponent(path)
            before[file] = try Data(contentsOf: file)
            var page = try #require(
                try JSONSerialization.jsonObject(with: store.read(path)) as? [String: Any]
            )
            change(&page)
            let data = try JSONSerialization.data(withJSONObject: page)
            try FileManager.default.removeItem(at: file)
            try store.write(data, at: path)
        }
        return { [before] in
            for (file, data) in before { try data.write(to: file) }
        }
    }

    func attest(
        _ apps: [String]?,
        display: UInt32 = 1,
        isProven: Bool = true,
        rules: RecordedRules? = VisualFixture.standard
    ) throws {
        let writer = CoverageWriter(
            database: fixture.database,
            files: VisualFixture.media(fixture.folder, fixture.mediaKey)
        )
        let segments = try fixture.database.video.segments(
            from: fixture.start - 60,
            to: fixture.start + 60
        )
        for segment in segments where segment.displayID == display {
            let list = apps.map { VisibleApps(bundleIDs: $0.sorted(), browserWindows: 0) }
            let slots = fixture.frames.filter { $0.videoSegmentID == segment.id }.map { frame in
                CoverageSlot(
                    start: frame.capturedAt,
                    end: frame.capturedAt + 0.001,
                    state: .fresh(offsetMilliseconds: frame.offsetMilliseconds, source: .stream),
                    apps: isProven ? list : nil,
                    seenApps: isProven ? nil : list
                )
            }
            try writer.attest(
                segment,
                evidence: SegmentEvidence(
                    session: CaptureSessionID(),
                    slots: slots,
                    attribution: .captureFilter,
                    rules: rules
                )
            )
        }
    }
}

@Test(arguments: ExcludedPage.all)
func picturesOfAPageExcludedLaterStayIn(_ page: ExcludedPage) async throws {
    let rig = try await Rig.start { [page.moment(at: $0 - 60)] }
    defer { rig.stop() }
    try rig.fixture.configure(recordsPrivate)
    try await rig.expectShared([0, 1, 2, 3])
    #expect(try await rig.nearest(2) == 1)

    try rig.fixture.configure(page.settings)

    try await rig.expectShared([])
    #expect(try await rig.nearest(2) == nil)
    let own = try await rig.pageToken()
    #expect(try await rig.listed(token: own).ids == [0, 1, 2, 3])
    #expect(try await rig.byID(token: own) == [0, 1, 2, 3])
}

@Test(arguments: ExcludedPage.all)
func picturesWithinTwoSecondsOfAnExcludedPageStayIn(_ page: ExcludedPage) async throws {
    let rig = try await Rig.start { start in
        [
            VisualFixture.moment(at: start - 1, until: start + 2.5),
            page.moment(at: start + 3),
            VisualFixture.moment(at: start + 3.9, until: start + 9, title: "Canvas 2"),
        ]
    }
    defer { rig.stop() }
    try rig.fixture.configure(recordsPrivate)
    try await rig.expectShared([0, 1, 2, 3])

    try rig.fixture.configure(page.settings)

    try await rig.expectShared([0, 3])
    #expect(try await rig.nearest(2) == 0)
    #expect(try await rig.nearest(4) == 3)
    let first = try await rig.listed(limit: 1)
    #expect(first.ids == [0] && first.more)
    let both = try await rig.listed(limit: 2)
    #expect(both.ids == [0, 3] && !both.more)
}

@Test(arguments: ExcludedPage.all)
func anExcludedPageThatStoodStillCountsUntilTheNextPage(_ page: ExcludedPage) async throws {
    let rig = try await Rig.start { start in
        [
            page.moment(at: start - 60),
            VisualFixture.moment(at: start + 3, until: start + 9),
        ]
    }
    defer { rig.stop() }
    try rig.fixture.configure(recordsPrivate)
    try await rig.expectShared([0, 1, 2, 3])
    try rig.fixture.configure(page.settings)
    try await rig.expectShared([3])
}

@Test func aPrivateWindowThatStoodStillForAnHourStaysIn() async throws {
    let page = ExcludedPage.all[2]
    let rig = try await Rig.start { [page.moment(at: $0 - 3_600)] }
    defer { rig.stop() }
    #expect(rig.fixture.frames.allSatisfy { $0.momentRowID == nil })
    try rig.fixture.configure(recordsPrivate)
    try await rig.expectShared([0, 1, 2, 3])
    try rig.fixture.configure("{}")
    try await rig.expectShared([])
}

@Test func aLongOpenPageCountsBehindTwoQuickOnes() async throws {
    let page = ExcludedPage.all[0]
    let rig = try await Rig.start { start in
        [
            page.moment(at: start - 900),
            VisualFixture.moment(at: start + 0.5, until: nil, title: "Canvas 2"),
            VisualFixture.moment(at: start + 1, until: start + 9),
        ]
    }
    defer { rig.stop() }
    try rig.fixture.configure(page.settings)
    try await rig.expectShared([2, 3])
}

@Test(arguments: [true, false])
func picturesOfRecallsWindowsStayInAfterTheExclusionsChange(hasFile: Bool) async throws {
    let rig = try await Rig.start { start in
        [
            VisualFixture.moment(
                at: start - 1,
                until: start + 9,
                bundleID: OwnApp.bundleID
            )
        ]
    }
    defer { rig.stop() }
    let database = rig.fixture.database
    let copy = try #require(
        try database.moments.moments(from: .distantPast, to: .distantFuture).first
    )
    let old = try #require(
        try database.video.segments(from: .distantPast, to: .distantFuture).first
    )
    try database.video.deleteSegment(id: try #require(old.id))
    var movie = old
    movie.id = nil
    let pictures = rig.fixture.frames.map {
        PendingFrame(capturedAt: $0.capturedAt, offsetMilliseconds: $0.offsetMilliseconds)
    }
    _ = try database.insertVideo(movie, frames: pictures, showing: [copy.id])
    let id = try #require(
        try database.video.frames(from: .distantPast, to: .distantFuture).first?.id
    )
    let file = rig.fixture.folder.appendingPathComponent(UserSettings.fileName)
    func setRules(_ settings: String?) throws {
        try? FileManager.default.removeItem(at: file)
        if let settings { try rig.fixture.configure(settings) }
    }
    func isShared(_ queries: RecallQueries, _ settings: String = "{}") async throws -> [Bool] {
        let asked = try? queries.refreshingClaudeFilter()
        let span = ["since": rig.stamp(-5), "until": rig.stamp(30)]
        let listed = try asked?.frames(QueryParameters(span)).frames.count ?? 0
        #expect(listed == 0 || listed == 4)
        let one = try? await asked?.frameImage(QueryParameters(["id": "\(id)"]))
        let origin = TestOrigin()
        let rules = try VisualFixture.rules(settings)
        origin.fallback.update {
            $0 = .witnessed(bundleIDs: [OwnApp.bundleID], browserWindows: 0, rules: rules)
        }
        let still = try? await queries.visualPreview(frameID: id, origin: origin).get()
        return [listed == 4, one != nil, still != nil]
    }
    let before = hasFile ? "{}" : nil
    try setRules(before)
    _ = try WindowCopyRules.note(
        copy.id,
        under: ConfigFile.load(dataDirectory: rig.fixture.folder),
        in: rig.fixture.folder,
        database: database
    )
    #expect(try await isShared(rig.fixture.queries()) == [true, true, true])
    let queries = rig.fixture.queries()
    try setRules(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    #expect(try await isShared(queries) == [false, false, false])
    try setRules(nil)
    #expect(throws: APIError.self) { try queries.refreshingClaudeFilter() }
    #expect(try await isShared(queries) == [false, false, false])
    try setRules("{}")
    #expect(try await isShared(rig.fixture.queries()) == [true, true, true])

    for key in ["neverBrowserBundleIDs", "alwaysBrowserBundleIDs"] {
        let fork = #"{"\#(key)":["org.example.fork"]}"#
        try setRules(fork)
        #expect(try await isShared(rig.fixture.queries(), fork) == [false, false, false])
        _ = try WindowCopyRules.note(
            copy.id,
            under: ConfigFile.load(dataDirectory: rig.fixture.folder),
            in: rig.fixture.folder,
            database: database
        )
        #expect(try await isShared(rig.fixture.queries(), fork) == [true, true, true])
        try setRules("{}")
        #expect(try await isShared(rig.fixture.queries()) == [false, false, false])
    }
}

@Test func theAnswerDoesNotTellAKeptPictureFromAMissingOne() async throws {
    let page = ExcludedPage.all[0]
    let rig = try await Rig.start { [page.moment(at: $0 - 60)] }
    defer { rig.stop() }
    try rig.fixture.configure(page.settings)
    let kept = try #require(rig.fixture.frames[1].id)
    let missing: Int64 = 9_999
    func answer(_ query: String, without part: String = "") async throws -> String {
        let (response, body) = try await rig.get("/v1/frame?\(query)")
        #expect(response.statusCode == 404)
        return String(decoding: body, as: UTF8.self).replacingOccurrences(of: part, with: "")
    }
    let byID = try await answer("id=\(kept)", without: "id \(kept).")
    #expect(try await answer("id=\(missing)", without: "id \(missing).") == byID)
    #expect(byID.contains("own rules"))
    let nearby = try await answer("at=\(rig.stamp(2))")
    #expect(try await answer("at=\(rig.stamp(-86_400))") == nearby)
    #expect(nearby.contains("own rules") && !nearby.contains("Vault"))
}

@Test func aPageThatStayedOpenCountsUntilItWasLastSeen() async throws {
    let page = ExcludedPage.all[0]
    let rig = try await Rig.start { start in
        [
            page.moment(at: start - 300, until: start + 1),
            VisualFixture.moment(at: start - 200, until: start + 9),
        ]
    }
    defer { rig.stop() }
    try rig.fixture.configure(page.settings)
    try await rig.expectShared([2, 3])
}

@Test(arguments: [
    "{}", recordsPrivate, #"{"excludedBundleIDs":["com.example.Vault"]}"#,
    #"{"excludedHosts":["clinic.example"]}"#,
])
func ordinaryPicturesGoOutUnderOtherExclusions(settings: String) async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure(settings)
    try await rig.expectShared([0, 1, 2, 3])
    #expect(try await rig.nearest(2) == 1)
}

@Test func picturesWithoutAPageStayInWhileAnythingIsHiddenOrExcluded() async throws {
    let rig = try await Rig.start { _ in [] }
    defer { rig.stop() }
    #expect(rig.fixture.frames.allSatisfy { $0.momentRowID == nil })
    for settings in ["{}", recordsPrivate] {
        try rig.fixture.configure(settings)
        try await rig.expectShared([0, 1, 2, 3])
    }
    for settings in [
        #"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#,
        #"{"excludedBundleIDs":["com.example.Vault"]}"#,
        #"{"excludedHosts":["clinic.example"]}"#,
    ] {
        try rig.fixture.configure(settings)
        try await rig.expectShared([])
    }
}

@Test func aPageThatIsGoneCountsAsNoPage() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    try await rig.expectShared([0, 1, 2, 3])
    let all = try rig.fixture.database.moments.delete(from: .distantPast, to: .distantFuture)
    #expect(all == 1)
    try await rig.expectShared([])
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
}

@Test func aPartOfAnExcludedAppInFrontKeepsThePictureInWithoutAList() async throws {
    let rig = try await Rig.start {
        [
            VisualFixture.moment(
                at: $0 - 1,
                until: $0 + 9,
                bundleID: "com.example.suite.viewer"
            )
        ]
    }
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.suite"]}"#)
    try await rig.expectShared([])
}

@Test func aSavedListThatNamesAnExcludedAppKeepsThePictureIn() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID, vault])
    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.Other"]}"#)
    try await rig.expectShared([0, 1, 2, 3])
    for excluded in ["com.example.Vault", "com.example"] {
        try rig.fixture.configure(#"{"excludedBundleIDs":["\#(excluded)"]}"#)
        try await rig.expectShared([])
        #expect(try await rig.nearest(2) == nil)
    }
}

@Test func anUnprovenListStillKeepsAPictureInAfterALaterExclusion() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID, vault], isProven: false)
    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.Other"]}"#)
    try await rig.expectShared([0, 1, 2, 3])
    let id = try #require(rig.fixture.frames[1].id)
    let unproven = await rig.queries.visualPreview(frameID: id, origin: VisualCoverageOrigin())
    #expect(unproven == .failure(.unprovenOrigin))
    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    try await rig.expectShared([])
    #expect(try await rig.nearest(2) == nil)
}

@Test func aPrivateBrowserThatOnlyRunsKeepsNoPictureIn() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID, "org.torproject.torbrowser"])
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
    let still = try await rig.queries.visualPreview(
        frameID: try #require(rig.fixture.frames[1].id),
        origin: rig.fixture.origin
    ).get()
    #expect(still.frameID == rig.fixture.frames[1].id)
}

@Test(arguments: [[VisualFixture.bundleID], nil] as [[String]?], [true, false])
func picturesRecordedWithPrivateWindowsNeverGoOut(apps: [String]?, isProven: Bool) async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest(apps, isProven: isProven, rules: VisualFixture.rules(recordsPrivate))
    for settings in ["{}", recordsPrivate] {
        try rig.fixture.configure(settings)
        try await rig.expectShared([])
        #expect(try await rig.nearest(2) == nil)
        #expect(try await rig.listed(limit: 1).more == false)
    }
    let page = try await rig.pageToken()
    #expect(try await rig.listed(token: page).ids == [0, 1, 2, 3])
    #expect(try await rig.byID(token: page) == [0, 1, 2, 3])
}

@Test(arguments: ExcludedPage.all.suffix(2))
func theSavedChoiceToLeavePrivateWindowsOutKeepsThePictureIn(_ page: ExcludedPage) async throws {
    let rig = try await Rig.start { [page.moment(at: $0 - 1, until: $0 + 9)] }
    defer { rig.stop() }
    try rig.fixture.configure(recordsPrivate)
    try await rig.expectShared([0, 1, 2, 3])
    let choice = RecordChoiceFile.url(in: rig.fixture.folder)
    let steps: [(saved: String, shown: [Int])] = [
        (#"{"choice":"privateWindowsLeftOut"}"#, []),
        (#"{"choice":"notChosen"}"#, [0, 1, 2, 3]),
        ("", []),
        (#"{"choice":"everyWindow"}"#, [0, 1, 2, 3]),
        ("{", []),
    ]
    for step in steps {
        try Data(step.saved.utf8).write(to: choice)
        try await rig.expectShared(step.shown)
    }
    try FileManager.default.removeItem(at: choice)
    try await rig.expectShared([0, 1, 2, 3])
}

@Test func picturesRecordedWithoutPrivateWindowsStillGoOutBesideOthers() async throws {
    let rig = try await Rig.start(displays: [1, 2], moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID], display: 1)
    try rig.attest([VisualFixture.bundleID], display: 2, rules: VisualFixture.rules(recordsPrivate))
    let ordinary = rig.fixture.frames.indices.filter { rig.fixture.frames[$0].displayID == 1 }
    for settings in ["{}", recordsPrivate] {
        try rig.fixture.configure(settings)
        try await rig.expectShared(ordinary)
        let near = try #require(try await rig.nearest(2))
        #expect(ordinary.contains(near))
    }
}

@Test func picturesWithoutSavedRulesFollowTheOtherRules() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID], rules: nil)
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
}

@Test func aDamagedListKeepsThePictureIn() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
    try rig.attest([VisualFixture.bundleID])
    try await rig.expectShared([0, 1, 2, 3])
    let id = try #require(rig.fixture.frames[1].id)
    let missing: Int64 = 9_999
    try rig.damageLists()
    try await rig.expectShared([])
    #expect(try await rig.nearest(2) == nil)
    let kept = String(decoding: try await rig.get("/v1/frame?id=\(id)").1, as: UTF8.self)
    let none = String(decoding: try await rig.get("/v1/frame?id=\(missing)").1, as: UTF8.self)
    #expect(
        kept.replacingOccurrences(of: "\(id)", with: "")
            == none.replacingOccurrences(of: "\(missing)", with: "")
    )
    let own = try await rig.pageToken()
    #expect(try await rig.listed(token: own).ids == [0, 1, 2, 3])
}

@Test func aListThatCannotBeOpenedKeepsThePictureIn() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    try rig.attest([VisualFixture.bundleID])
    try await rig.expectShared([0, 1, 2, 3])
    let lists = rig.fixture.folder.appendingPathComponent("coverage").path
    let files = FileManager.default
    let before = try #require(try files.attributesOfItem(atPath: lists)[.posixPermissions])
    try files.setAttributes([.posixPermissions: 0], ofItemAtPath: lists)
    defer { try? files.setAttributes([.posixPermissions: before], ofItemAtPath: lists) }
    try await rig.expectShared([])
    try files.setAttributes([.posixPermissions: before], ofItemAtPath: lists)
    try await rig.expectShared([0, 1, 2, 3])
}

@Test func aListFromALaterVersionKeepsThePictureIn() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    try rig.attest([VisualFixture.bundleID])
    let changes: [@Sendable (inout [String: Any]) -> Void] = [
        { $0["rules"] = ["later": true] },
        { $0["version"] = CoverageLimits.version + 1 },
        { $0["slots"] = ["later": true] },
    ]
    for change in changes {
        try await rig.expectShared([0, 1, 2, 3])
        let restore = try rig.rewriteLists(change)
        try await rig.expectShared([])
        try restore()
    }
}

@Test func settingsThatCannotBeReadShareNoPicture() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.fixture.configure("{")
    let id = try #require(rig.fixture.frames[1].id)
    for path in ["/v1/frames", "/v1/frame?id=\(id)"] {
        #expect(try await rig.get(path).0.statusCode == 500)
    }
}

@Test func theRulesInUseCountWithoutASettingsFile() async throws {
    let page = ExcludedPage.all[0]
    var known = ExclusionList.defaults
    known.bundleIDs.insert(vault)
    let inUse = LiveExclusions(.defaults)
    let rig = try await Rig.start(exclusions: inUse) { [page.moment(at: $0 - 60)] }
    defer { rig.stop() }
    try await rig.expectShared([0, 1, 2, 3])
    inUse.replace(bundleIDs: known.bundleIDs, hosts: known.hosts)
    try await rig.expectShared([])
    try rig.fixture.configure("{}")
    try await rig.expectShared([0, 1, 2, 3])
}

@Test func lostSettingsShareNoPictureUntilTheyAreBack() async throws {
    let rig = try await Rig.start(moments: Rig.ordinary)
    defer { rig.stop() }
    for settings in ["{}", recordsPrivate] {
        try rig.fixture.configure(settings)
        try await rig.expectShared([0, 1, 2, 3])
        try rig.loseSettings()
        try await rig.expectNoAnswer()
        try rig.fixture.configure(settings)
        try await rig.expectShared([0, 1, 2, 3])
    }
}

@Test(
    arguments: [
        #"{"excludedBundleIDs":["com.example.Vault"]}"#,
        #"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#,
    ],
    [true, false]
)
func aRuleSetDuringTheRequestStillCounts(settings: String, byTime: Bool) async throws {
    let rig = try await Rig.start(
        whenOpened: { try? VisualFixture.configure(settings, in: $0) }
    ) { [ExcludedPage.all[0].moment(at: $0 - 1, until: $0 + 9)] }
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    let id = try #require(rig.fixture.frames[1].id)
    let (response, body) = try await rig.get(
        "/v1/frame?\(byTime ? "at=\(rig.stamp(2))" : "id=\(id)")"
    )
    #expect(response.statusCode == 404)
    let answer = String(decoding: body, as: UTF8.self)
    #expect(answer.contains(byTime ? "within 10 minutes" : "id \(id)."))
    #expect(answer.contains("own rules"))
}

@Test func theImageToolAsksTheSameRule() async throws {
    let rig = try await Rig.start(moments: Rig.afterAStillPage)
    defer { rig.stop() }
    let id = try #require(rig.fixture.frames[1].id)
    let origin = rig.fixture.origin
    func look() async -> Result<VisualStill, VisualWithheld> {
        await rig.queries.visualPreview(frameID: id, origin: origin)
    }
    try rig.fixture.configure("{}")
    #expect(try await look().get().frameID == id)

    try rig.fixture.configure(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    #expect(await look() == .failure(.protected))
    try rig.loseSettings()
    #expect(await look() == .failure(.settingsUnreadable))
    try rig.fixture.configure("{}")
    #expect(try await look().get().frameID == id)
}

@Test func theImageToolNeverSharesAPrivateWindow() async throws {
    for page in ExcludedPage.all.suffix(2) {
        let rig = try await Rig.start { [page.moment(at: $0 - 1, until: $0 + 9)] }
        defer { rig.stop() }
        try rig.fixture.configure(recordsPrivate)
        try await rig.expectShared([0, 1, 2, 3])
        let id = try #require(rig.fixture.frames[1].id)
        let origin = TestOrigin()
        let rules = try VisualFixture.rules()
        origin.fallback.update {
            $0 = .witnessed(bundleIDs: [page.bundleID], browserWindows: 1, rules: rules)
        }
        let still = await rig.queries.visualPreview(frameID: id, origin: origin)
        #expect(still == .failure(.protected))
    }
}

private let excludesVault = #"{"excludedBundleIDs":["com.example.Vault"]}"#

private struct ExcludesDuringTheRead: VisualOrigin {
    let folder: URL

    func surface(of frame: FrameRecord, database: RecallDatabase, files: LazyMediaFiles?) throws
        -> VisualSurface
    {
        try VisualFixture.configure(excludesVault, in: folder)
        return TestOrigin.witnessed
    }
}

@Test func aRuleSetAfterThePreviewStopsTheApprovedPicture() async throws {
    let rig = try await Rig.start(moments: Rig.afterAStillPage)
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    let frame = rig.fixture.frames[1]
    let still = try await rig.fixture.preview(frame).get()
    let approval = VisualApprovedStill(
        frameID: still.frameID,
        displayID: still.displayID,
        capturedAt: still.capturedAt,
        sha256: still.sha256
    )
    func deliver(_ origin: any VisualOrigin) async -> Result<[VisualStill], VisualWithheld> {
        await rig.queries.visualDelivery(
            .instant(frame.capturedAt),
            approved: [approval],
            origin: origin,
            now: { Date() }
        )
    }
    #expect(try await deliver(rig.fixture.origin).get().map(\.frameID) == [still.frameID])

    let whileDrawing = ExcludesDuringTheRead(folder: rig.fixture.folder)
    #expect(await deliver(whileDrawing) == .failure(.protected))
    #expect(await deliver(rig.fixture.origin) == .failure(.protected))
}

@Test func aRuleSetWhileThePreviewIsDrawnStopsIt() async throws {
    let rig = try await Rig.start(moments: Rig.afterAStillPage)
    defer { rig.stop() }
    try rig.fixture.configure("{}")
    let id = try #require(rig.fixture.frames[1].id)
    let origin = ExcludesDuringTheRead(folder: rig.fixture.folder)
    #expect(await rig.queries.visualPreview(frameID: id, origin: origin) == .failure(.protected))
}

@Test func anExcludedAppOnOneDisplayKeepsOnlyThatDisplayIn() async throws {
    let rig = try await Rig.start(displays: [1, 2], moments: Rig.ordinary)
    defer { rig.stop() }
    try rig.attest([VisualFixture.bundleID], display: 1)
    try rig.attest([vault], display: 2)
    try rig.fixture.configure("{}")
    try await rig.expectShared(Array(rig.fixture.frames.indices))
    try rig.fixture.configure(excludesVault)
    try await rig.expectShared(
        rig.fixture.frames.indices.filter { rig.fixture.frames[$0].displayID == 1 }
    )
}
