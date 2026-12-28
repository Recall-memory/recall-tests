import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallServer

extension RegionBoard {
    fileprivate static let sketch = VisibleApps(
        bundleIDs: [VisualFixture.bundleID],
        browserWindows: 0
    )
    fileprivate static let wide = VisibleApps(
        bundleIDs: [VisualFixture.bundleID, "example.vault"],
        browserWindows: 1
    )
    fileprivate static let rules = [
        #"{"claudeHiddenBundleIDs":["example.vault"]}"#,
        #"{"claudeHiddenHosts":["bank.example.org"]}"#,
    ]

    fileprivate static func covered() async throws -> RegionBoard {
        try await make(witness: VisualCoverageOrigin())
    }

    fileprivate func attest(
        apps: VisibleApps?,
        attribution: AppAttribution,
        rules: RecordedRules? = VisualFixture.standard
    ) throws {
        let writer = CoverageWriter(
            database: database,
            files: VisualFixture.media(folder, mediaKey)
        )
        let segments = try database.video.segments(
            from: start.addingTimeInterval(-60),
            to: start.addingTimeInterval(60)
        )
        for segment in segments {
            let slots = frames.filter { $0.videoSegmentID == segment.id }.map { frame in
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

    fileprivate var asking: [String: Any] {
        ["at": at(2), "display": 1, "region": RegionBoard.region]
    }
}

struct MCPVisualRegionCoverageTests {
    @Test func aRegionIsOfferedOnlyFromAPageTheCaptureFilterAttributed() async throws {
        let region = try #require(VisualRegion(RegionBoard.region))
        let pages: [(name: String, apps: VisibleApps?, attribution: AppAttribution?)] = [
            ("no page", nil, nil),
            ("no apps", nil, .captureFilter),
            ("window listings", RegionBoard.sketch, .windowListings),
            ("capture filter", RegionBoard.sketch, .captureFilter),
        ]
        for page in pages {
            let board = try await RegionBoard.covered()
            defer { board.remove() }
            if let attribution = page.attribution {
                try board.attest(apps: page.apps, attribution: attribution)
            }
            let server = board.server()
            let newest = try #require(board.frames.last?.id)
            let part = await board.queries().visualPreview(
                frameID: newest,
                region: region,
                origin: VisualCoverageOrigin()
            )
            let whole = await board.queries().visualPreview(
                frameID: newest,
                origin: VisualCoverageOrigin()
            )

            guard page.name == "capture filter" else {
                try await board.expectNoOffer(server, board.asking)
                let pending = try board.emptyAttempt()
                #expect(pending.region == region, "\(page.name)")
                #expect(part == .failure(.unprovenOrigin), "\(page.name)")
                #expect(whole == .failure(.unprovenOrigin), "\(page.name)")
                #expect(pending.candidates.isEmpty, "\(page.name)")
                #expect(!(board.witness is TestOrigin), "\(page.name)")
                let frame = try #require(board.frames.last)
                let unseen = VisualApprovedStill(
                    frameID: newest,
                    displayID: frame.displayID,
                    capturedAt: frame.capturedAt,
                    sha256: String(repeating: "0", count: 64),
                    crop: VisualCrop(region: region, frameWidth: 320, frameHeight: 192)
                )
                #expect(board.approve(pending, unseen) == .outsideLimits, "\(page.name)")
                #expect(try await board.fetch(server, pending).isAwaiting, "\(page.name)")
                board.gate.decline(attempt: pending.attempt)
                #expect(board.gate.status(attempt: pending.attempt) == .declined)
                #expect(try await board.fetch(server, pending).isUnavailable, "\(page.name)")
                continue
            }
            let pending = try await board.ask(server, board.asking)
            #expect(pending.region == region, "\(page.name)")
            let shown = try part.get()
            let full = try whole.get()
            #expect(pending.candidates == [newest])
            #expect(shown.crop?.rect == CGRect(x: 112, y: 76, width: 128, height: 59))
            #expect(full.crop == nil && shown.sha256 != full.sha256)
            #expect(recorded(board.approve(pending, VisualApprovedStill(shown))))
            let reply = try await board.fetch(server, pending)
            #expect(reply.images == [shown.image])
            let disclosed = try #require(reply.stills.first?["region"] as? [String: Any])
            #expect(disclosed["asked"] as? String == RegionBoard.region)
            #expect(board.gate.status(attempt: pending.attempt) == .delivered)
            #expect(try await board.fetch(server, pending).isUnavailable)
            #expect(!board.hasPlaintextMedia)
        }
    }

    @Test func theCaptureWitnessKeepsARegionBoundToItsCoordinatesFrameAndBytes() async throws {
        let board = try await RegionBoard.covered()
        defer { board.remove() }
        try board.attest(apps: RegionBoard.sketch, attribution: .captureFilter)
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))
        let twin = try #require(VisualRegion("351,401,399,299"))
        let other = try #require(VisualRegion("0,0,400,400"))

        let pending = try await board.ask(server, board.asking)
        let whole = try await board.preview(pending, region: nil).get()
        let part = try await board.preview(pending, region: region).get()
        let samePixels = try await board.preview(pending, region: twin).get()
        let elsewhere = try await board.preview(pending, region: other).get()
        #expect(samePixels.sha256 == part.sha256 && samePixels.crop != part.crop)
        #expect(board.approve(pending, VisualApprovedStill(whole)) == .outsideLimits)
        #expect(board.approve(pending, VisualApprovedStill(samePixels)) == .outsideLimits)
        #expect(board.approve(pending, VisualApprovedStill(elsewhere)) == .outsideLimits)
        let earlierID = try #require(board.frames.first?.id)
        let earlier = try await board.queries().visualPreview(
            frameID: earlierID,
            region: region,
            origin: VisualCoverageOrigin()
        ).get()
        #expect(board.approve(pending, VisualApprovedStill(earlier)) == .outsideLimits)
        #expect(board.gate.status(attempt: pending.attempt) == .awaiting)

        let otherBytes = VisualApprovedStill(
            frameID: part.frameID,
            displayID: part.displayID,
            capturedAt: part.capturedAt,
            sha256: elsewhere.sha256,
            crop: part.crop
        )
        #expect(recorded(board.approve(pending, otherBytes)))
        #expect(try await board.fetch(server, pending).isUnavailable)
        #expect(board.gate.status(attempt: pending.attempt) == .failed)

        let tooLarge = try await screenImage(
            server,
            ["at": board.at(2), "display": 1, "region": "0,0,1000,501"]
        )
        #expect(tooLarge.isError && tooLarge.text == VisualTool.regionRules)

        let again = try await board.ask(server, board.asking)
        #expect(board.asked.value.count == 2)
        #expect(recorded(board.approve(again, VisualApprovedStill(part))))
        #expect(try await board.fetch(server, again).images == [part.image])
        #expect(board.gate.status(attempt: again.attempt) == .delivered)
    }

    @Test func hideRulesChangedAfterAnApprovedRegionWithholdIt() async throws {
        let region = try #require(VisualRegion(RegionBoard.region))
        let cases: [String?] = [nil] + RegionBoard.rules.map { $0 }
        for rule in cases {
            let board = try await RegionBoard.covered()
            defer { board.remove() }
            try board.attest(
                apps: RegionBoard.wide,
                attribution: .captureFilter
            )
            let server = board.server()
            let label = rule ?? "unchanged"

            let pending = try await board.ask(server, board.asking)
            let part = try await board.preview(pending, region: region).get()
            #expect(recorded(board.approve(pending, VisualApprovedStill(part))), "\(label)")
            if let rule { try VisualFixture.configure(rule, in: board.folder) }

            let reply = try await board.fetch(server, pending)

            if rule == nil {
                #expect(reply.images == [part.image], "\(label)")
                #expect(board.gate.status(attempt: pending.attempt) == .delivered, "\(label)")
            } else {
                #expect(reply.isUnavailable, "\(label)")
                #expect(board.gate.status(attempt: pending.attempt) == .failed, "\(label)")
                let hidden = try await board.preview(pending, region: region)
                #expect(hidden == .failure(.unprovenOrigin), "\(label)")
                try await board.expectNoOffer(server, board.asking)
            }
            #expect(!board.hasPlaintextMedia, "\(label)")
        }
    }

    @Test func losingTheCaptureRecordAfterAnApprovedRegionWithholdsIt() async throws {
        let board = try await RegionBoard.covered()
        defer { board.remove() }
        try board.attest(apps: RegionBoard.sketch, attribution: .captureFilter)
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))

        let pending = try await board.ask(server, board.asking)
        let part = try await board.preview(pending, region: region).get()
        #expect(recorded(board.approve(pending, VisualApprovedStill(part))))
        try FileManager.default.removeItem(at: board.folder.appendingPathComponent("coverage"))

        #expect(try await board.fetch(server, pending).isUnavailable)
        #expect(board.gate.status(attempt: pending.attempt) == .failed)
        #expect(try await board.preview(pending, region: region) == .failure(.unprovenOrigin))
        #expect(!board.hasPlaintextMedia)
    }
}
