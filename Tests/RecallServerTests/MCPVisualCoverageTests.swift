import Foundation
import RecallCore
import RecallScreen
import RecallStorage
import Testing

@testable import RecallKit
@testable import RecallServer

private func attest(
    _ fixture: VisualFixture,
    apps: VisibleApps?,
    attribution: AppAttribution,
    rules: RecordedRules? = VisualFixture.standard
) throws {
    let writer = CoverageWriter(
        database: fixture.database,
        files: VisualFixture.media(fixture.folder, fixture.mediaKey)
    )
    let segments = try fixture.database.video.segments(
        from: fixture.start.addingTimeInterval(-60),
        to: fixture.start.addingTimeInterval(60)
    )
    for segment in segments {
        let slots = fixture.frames.filter { $0.videoSegmentID == segment.id }.map { frame in
            CoverageSlot(
                start: frame.capturedAt,
                end: frame.capturedAt.addingTimeInterval(0.001),
                state: .fresh(offsetMilliseconds: frame.offsetMilliseconds, source: .stream),
                apps: apps
            )
        }
        try writer.attest(
            segment,
            evidence: SegmentEvidence(
                session: CaptureSessionID(),
                slots: slots,
                attribution: attribution,
                rules: rules
            )
        )
    }
}

private struct CoveredSharing {
    let user: VisualUser
    let gate: VisualGate
    let server: VisualRelay

    init(
        _ fixture: VisualFixture,
        origin: any VisualOrigin = VisualCoverageOrigin(),
        limits: VisualLimits = VisualFixture.limits
    ) throws {
        let user = VisualUser(queries: fixture.queries(), origin: VisualCoverageOrigin())
        let gate = VisualGate(
            trust: fixture.trust,
            origin: origin,
            locked: { false },
            limits: limits,
            onEvent: { user.handle($0) },
            clock: { user.now.value },
            pause: { try await user.pause($0, limits: limits) }
        )
        user.gate.update { $0 = gate }
        let connection = try gate.attest(
            VisualFixture.evidence(
                registration: fixture.registration,
                observedAt: user.now.value
            )
        ).get()
        let channel = VisualChannel(gate: gate, connection: connection)
        server = VisualRelay(
            server: MCPServer(queries: fixture.queries(), visual: channel),
            channel: channel,
            release: .whole
        )
        self.user = user
        self.gate = gate
    }

    func approveNext(_ frame: FrameRecord) throws {
        let id = try #require(frame.id)
        user.plans.update { $0[id] = .approve }
    }
}

private struct OriginCheck: Equatable {
    let surface: VisualSurface
    let approved: Bool
}

private struct ChangeAfterApproval: VisualOrigin {
    let inner = VisualCoverageOrigin()
    let user = VisualLocks<VisualUser?>(nil)
    let checks = VisualLocks<[OriginCheck]>([])
    let beforeReading: Bool
    let change: @Sendable () -> Void

    func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface {
        let approved = user.value?.submissions.value.isEmpty == false
        let first = approved && !checks.value.contains(where: \.approved)
        if first, beforeReading { change() }
        let surface = try inner.surface(of: frame, database: database, files: files)
        checks.update { $0.append(OriginCheck(surface: surface, approved: approved)) }
        if first, !beforeReading { change() }
        return surface
    }
}

struct MCPVisualCoverageTests {
    static let sketch = VisibleApps(bundleIDs: [VisualFixture.bundleID], browserWindows: 0)
    static let wide = VisibleApps(
        bundleIDs: [VisualFixture.bundleID, "example.vault"],
        browserWindows: 1
    )
    static let rules = [
        #"{"claudeHiddenBundleIDs":["example.vault"]}"#,
        #"{"claudeHiddenHosts":["bank.example.org"]}"#,
    ]

    @Test func onlyAFrameWithAVerifiedCaptureWitnessIsSharedOnce() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let sharing = try CoveredSharing(fixture)
        let frame = fixture.frames[1]
        let id = try #require(frame.id)
        let origin = VisualCoverageOrigin()

        let legacy = await fixture.queries().visualPreview(frameID: id, origin: origin)
        #expect(legacy == .failure(.unprovenOrigin))
        try sharing.approveNext(frame)
        #expect(try await screenImage(sharing.server, ["at": fixture.at(2)]).isUnavailable)

        try attest(fixture, apps: nil, attribution: .captureFilter)
        let unattributed = await fixture.queries().visualPreview(frameID: id, origin: origin)
        #expect(unattributed == .failure(.unprovenOrigin))

        let attested = try await VisualFixture.make()
        defer { attested.remove() }
        try attest(attested, apps: Self.sketch, attribution: .captureFilter)
        let shared = try CoveredSharing(attested)
        let shown = try await attested.queries()
            .visualPreview(frameID: try #require(attested.frames[1].id), origin: origin).get()
        try shared.approveNext(attested.frames[1])

        let reply = try await completedScreenImage(shared.server, ["at": attested.at(2)])

        #expect(reply.images == [shown.image])
        let request = try #require(reply.request)
        #expect(try await screenImage(shared.server, ["request": request]).isUnavailable)
        #expect(await shared.user.eventually { $0.open.isEmpty })
    }

    @Test func onlyAPageMarkedAsTheCaptureFilterProvesAStill() async throws {
        for attribution in [AppAttribution.windowListings, .captureFilter] {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            try attest(fixture, apps: Self.sketch, attribution: attribution)
            let sharing = try CoveredSharing(fixture)
            let frame = fixture.frames[1]
            let id = try #require(frame.id)
            let preview = await fixture.queries()
                .visualPreview(frameID: id, origin: VisualCoverageOrigin())
            try sharing.approveNext(frame)

            let reply = try await completedScreenImage(sharing.server, ["at": fixture.at(2)])

            let offered = sharing.user.requests.value.map(\.candidates)
            if attribution == .captureFilter {
                let shown = try preview.get()
                #expect(offered == [[id]], "\(attribution)")
                #expect(reply.images == [shown.image], "\(attribution)")
            } else {
                #expect(preview == .failure(.unprovenOrigin), "\(attribution)")
                #expect(offered.isEmpty, "\(attribution)")
                #expect(reply.request == nil)
                #expect(reply.isUnavailable, "\(attribution)")
            }
            #expect(await sharing.user.eventually { $0.open.isEmpty }, "\(attribution)")
            #expect(!fixture.hasPlaintextMedia, "\(attribution)")
        }
    }

    @Test(
        arguments: [
            (nil, [OwnApp.bundleID], true, true),
            ("com.example.Vault", [OwnApp.bundleID], true, true),
            ("com.example.Vault", [OwnApp.bundleID, "example.sketch"], true, true),
            ("com.example.Vault", [OwnApp.bundleID], false, false),
            ("com.example.Vault", [OwnApp.bundleID, "com.example.Vault"], true, false),
            (OwnApp.bundleID, [OwnApp.bundleID], true, false),
        ] as [(String?, [String], Bool, Bool)]
    )
    func aRecallWindowsPictureFollowsItsOwnRow(
        hiding: String?,
        apps: [String],
        isNoted: Bool,
        isShown: Bool
    ) async throws {
        let fixture = try await VisualFixture.make(moments: { start in
            [
                VisualFixture.moment(
                    at: start.addingTimeInterval(-1),
                    until: start.addingTimeInterval(9),
                    bundleID: OwnApp.bundleID
                )
            ]
        })
        defer { fixture.remove() }
        if let hiding { try fixture.configure(#"{"claudeHiddenBundleIDs":["\#(hiding)"]}"#) }
        let database = fixture.database
        let copy = try #require(
            try database.moments.moments(from: .distantPast, to: .distantFuture).first
        )
        if isNoted {
            _ = try WindowCopyRules.note(
                copy.id,
                under: ConfigFile.load(dataDirectory: fixture.folder),
                in: fixture.folder,
                database: database
            )
        }
        let old = try #require(
            try database.video.segments(from: .distantPast, to: .distantFuture).first
        )
        try database.video.deleteSegment(id: try #require(old.id))
        var movie = old
        movie.id = nil
        let segment = try database.insertVideo(
            movie,
            frames: fixture.frames.map {
                PendingFrame(
                    capturedAt: $0.capturedAt,
                    offsetMilliseconds: $0.offsetMilliseconds
                )
            },
            showing: [copy.id]
        )
        let writer = CoverageWriter(
            database: database,
            files: VisualFixture.media(fixture.folder, fixture.mediaKey)
        )
        try writer.attest(
            segment,
            evidence: SegmentEvidence(
                session: CaptureSessionID(),
                slots: fixture.frames.map {
                    CoverageSlot(
                        start: $0.capturedAt,
                        end: $0.capturedAt.addingTimeInterval(0.001),
                        state: .fresh(offsetMilliseconds: $0.offsetMilliseconds, source: .stream),
                        apps: VisibleApps(bundleIDs: apps.sorted(), browserWindows: 0)
                    )
                },
                attribution: .captureFilter,
                rules: VisualFixture.standard
            )
        )
        let frames = try database.video.frames(from: .distantPast, to: .distantFuture)
        #expect(frames.count == fixture.frames.count)
        let preview = try await fixture.queries()
            .visualPreview(frameID: try #require(frames[1].id), origin: VisualCoverageOrigin())
        let isGiven = (try? preview.get()) != nil
        #expect(isGiven == isShown, "\(preview)")
        try fixture.configure(
            hiding.map {
                #"{"claudeHiddenBundleIDs":["\#($0)"],"excludedHosts":["clinic.example"]}"#
            } ?? #"{"excludedHosts":["clinic.example"]}"#
        )
        let later = await fixture.queries()
            .visualPreview(frameID: try #require(frames[1].id), origin: VisualCoverageOrigin())
        #expect((try? later.get()) == nil)
    }

    @Test func theCaptureReaderUsesTheHideRulesInEffectAtEachCheck() async throws {
        let standard = try VisualFixture.rules()
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        try attest(fixture, apps: Self.wide, attribution: .captureFilter, rules: standard)
        let frame = fixture.frames[1]
        let id = try #require(frame.id)
        let origin = VisualCoverageOrigin()
        let queries = fixture.queries()
        func check() throws -> VisualSurface {
            let evidence = try queries.visualEvidence(origin: origin)
            return try origin.surface(of: frame, database: evidence.shared, files: evidence.files)
        }
        let open = VisualSurface.witnessed(
            bundleIDs: Self.wide.bundleIDs,
            browserWindows: Self.wide.browserWindows,
            rules: standard
        )

        #expect(try check() == open)
        #expect((try? await queries.visualPreview(frameID: id, origin: origin).get()) != nil)
        for rule in Self.rules {
            try fixture.configure(rule)
            #expect(try check() == .unproven, "\(rule)")
            let hidden = await queries.visualPreview(frameID: id, origin: origin)
            #expect(hidden == .failure(.unprovenOrigin), "\(rule)")
            try fixture.configure("{}")
            #expect(try check() == open, "\(rule)")
        }
    }

    @Test func hideRulesChangedAfterTheApprovedPreviewWithholdThePixels() async throws {
        let standard = try VisualFixture.rules()
        let cases: [String?] = [nil] + Self.rules.map { $0 }
        for rule in cases {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            try attest(fixture, apps: Self.wide, attribution: .captureFilter, rules: standard)
            var limits = VisualFixture.limits
            limits.wait = .milliseconds(200)
            let sharing = try CoveredSharing(fixture, limits: limits)
            let go = VisualLocks(false)
            sharing.user.before.update { hook in
                hook = { _ in
                    for _ in 0..<2_000 where !go.value {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            let frame = fixture.frames[1]
            try sharing.approveNext(frame)
            let label = rule ?? "unchanged"

            let asked = try await screenImage(sharing.server, ["at": fixture.at(2)])
            #expect(asked.isAwaiting, "\(label)")
            let request = try #require(asked.request)
            go.update { $0 = true }
            #expect(await sharing.user.eventually { $0.statuses.value.values.contains(.approved) })
            let shown = try await fixture.queries()
                .visualPreview(frameID: try #require(frame.id), origin: VisualCoverageOrigin())
                .get()
            if let rule { try fixture.configure(rule) }

            let reply = try await screenImage(sharing.server, ["request": request])

            if rule == nil {
                #expect(reply.images == [shown.image], "\(label)")
            } else {
                #expect(reply.isUnavailable, "\(label)")
            }
            #expect(await sharing.user.eventually { $0.open.isEmpty }, "\(label)")
            #expect(!fixture.hasPlaintextMedia, "\(label)")
        }
    }

    @Test func hideRulesChangedWhileRetrievingWithholdThePixels() async throws {
        let standard = try VisualFixture.rules()
        let open = VisualSurface.witnessed(
            bundleIDs: Self.wide.bundleIDs,
            browserWindows: Self.wide.browserWindows,
            rules: standard
        )
        let cases: [String?] = [nil] + Self.rules.map { $0 }
        for rule in cases {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            try attest(fixture, apps: Self.wide, attribution: .captureFilter, rules: standard)
            let folder = fixture.folder
            let origin = ChangeAfterApproval(beforeReading: false) {
                try? VisualFixture.configure(rule ?? "{}", in: folder)
            }
            let sharing = try CoveredSharing(fixture, origin: origin)
            origin.user.update { $0 = sharing.user }
            let frame = fixture.frames[1]
            let shown = try await fixture.queries()
                .visualPreview(frameID: try #require(frame.id), origin: VisualCoverageOrigin())
                .get()
            try sharing.approveNext(frame)
            let label = rule ?? "unchanged"

            let reply = try await completedScreenImage(sharing.server, ["at": fixture.at(2)])

            #expect(
                origin.checks.value == [
                    OriginCheck(surface: open, approved: false),
                    OriginCheck(surface: open, approved: true),
                    OriginCheck(surface: rule == nil ? open : .unproven, approved: true),
                ],
                "\(label)"
            )
            if rule == nil {
                #expect(reply.images == [shown.image], "\(label)")
            } else {
                #expect(reply.isUnavailable, "\(label)")
            }
            #expect(await sharing.user.eventually { $0.open.isEmpty }, "\(label)")
            #expect(!fixture.hasPlaintextMedia, "\(label)")
        }
    }

    @Test func aPictureWithoutASavedListIsNeverShared() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let queries = fixture.queries()
        for config in ["{}", #"{"excludedHosts":["clinic.example"]}"#] {
            try fixture.configure(config)
            for frame in fixture.frames {
                let id = try #require(frame.id)
                let preview = await queries.visualPreview(
                    frameID: id,
                    origin: VisualCoverageOrigin()
                )
                #expect(preview == .failure(.unprovenOrigin))
            }
        }
        let sharing = try CoveredSharing(fixture)
        try sharing.approveNext(fixture.frames[1])
        #expect(try await screenImage(sharing.server, ["at": fixture.at(2)]).isUnavailable)
        #expect(sharing.user.requests.value.isEmpty)
    }

    @Test func aPictureWithABrowserNeedsEverythingExcludedNowToBeLeftOutThen() async throws {
        let clinic = #"{"excludedHosts":["clinic.example"]}"#
        let page = #"{"excludedHosts":["my.clinic.example"]}"#
        let both = #"{"excludedBundleIDs":["example.vault"],"excludedHosts":["clinic.example"]}"#
        let safari = VisibleApps(
            bundleIDs: ["com.apple.Safari", VisualFixture.bundleID],
            browserWindows: 1
        )
        let open = #"{"recordPrivateWindows":true}"#
        let cases: [(name: String, apps: VisibleApps, then: String?, now: String, shared: Bool)] = [
            ("same", Self.wide, "{}", "{}", true), ("same site", Self.wide, clinic, clinic, true),
            ("site taken off the list", Self.wide, clinic, "{}", true),
            ("narrower site", Self.wide, clinic, page, true),
            ("wider site", Self.wide, page, clinic, false),
            ("site added", Self.wide, "{}", clinic, false),
            ("older version", Self.wide, nil, "{}", false),
            ("private windows then", Self.wide, open, "{}", false),
            ("private windows now", Self.wide, "{}", open, true),
            ("app and site then", safari, both, both, true),
            ("app added, elsewhere", safari, clinic, both, true),
            ("app added, in the picture", Self.wide, clinic, both, false),
            ("site added, app elsewhere", safari, "{}", both, false),
            ("app and site added", Self.wide, "{}", both, false),
        ]
        for one in cases {
            try await expectPicture(one.apps, one.then, one.now, one.shared, one.name)
        }
    }

    @Test func aPictureWithoutABrowserNeedsOnlyTheSameWayOfChecking() async throws {
        let clinic = #"{"excludedHosts":["clinic.example"]}"#
        let open = #"{"recordPrivateWindows":true}"#
        let fork = #"{"neverBrowserBundleIDs":["org.example.fork","org.example.other"]}"#
        let same = #"{"neverBrowserBundleIDs":["org.example.Other","org.example.fork"]}"#
        let always = #"{"alwaysBrowserBundleIDs":["\#(VisualFixture.bundleID)"]}"#
        let bigger = VisibleApps(
            bundleIDs: ["com.example.suite.viewer", VisualFixture.bundleID],
            browserWindows: 0
        )
        let suite = #"{"excludedBundleIDs":["com.example.suite"]}"#
        let cases: [(name: String, apps: VisibleApps, then: String?, now: String, shared: Bool)] = [
            ("site added", Self.sketch, "{}", clinic, true),
            ("older version", Self.sketch, nil, "{}", false),
            ("private windows then", Self.sketch, open, "{}", false),
            ("private windows then and now", Self.sketch, open, open, false),
            ("a browser again", Self.sketch, fork, "{}", false),
            ("a browser no longer", Self.sketch, "{}", fork, false),
            ("another order", Self.sketch, fork, same, true),
            ("a browser from now on", Self.sketch, "{}", always, false),
            ("part of an app added", bigger, "{}", suite, false),
            ("part of an app", bigger, "{}", "{}", true),
        ]
        for one in cases {
            try await expectPicture(one.apps, one.then, one.now, one.shared, one.name)
        }
    }

    private func expectPicture(
        _ apps: VisibleApps,
        _ then: String?,
        _ now: String,
        _ isShared: Bool,
        _ name: String
    ) async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let rules = try then.map { try VisualFixture.rules($0) }
        try attest(fixture, apps: apps, attribution: .captureFilter, rules: rules)
        try fixture.configure(now)
        let id = try #require(fixture.frames[1].id)
        let preview = await fixture.queries()
            .visualPreview(frameID: id, origin: VisualCoverageOrigin())
        if isShared {
            #expect(try preview.get().frameID == id, "\(name)")
        } else {
            #expect(preview == .failure(.protected), "\(name)")
        }
    }

    @Test func aListSavedUnderAnotherCheckIsRefused() async throws {
        for (number, isShared) in [("3", true), ("2", false), ("1", false)] {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            let config = RecallConfig(dataDirectory: fixture.folder)
            let checks = [number] + BrowserDetection.checks(config).dropFirst()
            let rules = try #require(RecordedRules(config.exclusions, checks: checks))
            try attest(fixture, apps: Self.sketch, attribution: .captureFilter, rules: rules)
            let id = try #require(fixture.frames[1].id)
            let preview = await fixture.queries()
                .visualPreview(frameID: id, origin: VisualCoverageOrigin())
            if isShared {
                #expect(try preview.get().frameID == id)
            } else {
                #expect(preview == .failure(.protected))
            }
        }
    }

    @Test func aSiteExcludedAfterTheApprovalWithholdsThePicture() async throws {
        let standard = try VisualFixture.rules()
        for beforeReading in [true, false] {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            try attest(
                fixture,
                apps: Self.wide,
                attribution: .captureFilter,
                rules: standard
            )
            let folder = fixture.folder
            let origin = ChangeAfterApproval(beforeReading: beforeReading) {
                let clinic = #"{"excludedHosts":["clinic.example"]}"#
                try? VisualFixture.configure(clinic, in: folder)
            }
            let sharing = try CoveredSharing(fixture, origin: origin)
            origin.user.update { $0 = sharing.user }
            try sharing.approveNext(fixture.frames[1])
            let reply = try await completedScreenImage(sharing.server, ["at": fixture.at(2)])
            #expect(reply.isUnavailable, "\(beforeReading)")
            #expect(await sharing.user.eventually { $0.open.isEmpty }, "\(beforeReading)")
        }
    }

    @Test func losingTheCaptureRecordAfterApprovalWithholdsThePixels() async throws {
        let open = VisualSurface.witnessed(
            bundleIDs: Self.sketch.bundleIDs,
            browserWindows: Self.sketch.browserWindows,
            rules: VisualFixture.standard
        )
        for beforeReading in [true, false] {
            let fixture = try await VisualFixture.make()
            defer { fixture.remove() }
            try attest(fixture, apps: Self.sketch, attribution: .captureFilter)
            let coverage = fixture.folder.appendingPathComponent("coverage")
            let origin = ChangeAfterApproval(beforeReading: beforeReading) {
                try? FileManager.default.removeItem(at: coverage)
            }
            let sharing = try CoveredSharing(fixture, origin: origin)
            origin.user.update { $0 = sharing.user }
            try sharing.approveNext(fixture.frames[1])

            let reply = try await completedScreenImage(sharing.server, ["at": fixture.at(2)])

            let delivery = beforeReading ? [] : [OriginCheck(surface: open, approved: true)]
            #expect(
                origin.checks.value
                    == [OriginCheck(surface: open, approved: false)] + delivery
                    + [OriginCheck(surface: .unproven, approved: true)],
                "\(beforeReading)"
            )
            #expect(reply.isUnavailable, "\(beforeReading)")
            #expect(await sharing.user.eventually { $0.open.isEmpty }, "\(beforeReading)")
            #expect(!fixture.hasPlaintextMedia, "\(beforeReading)")
        }
    }
}
