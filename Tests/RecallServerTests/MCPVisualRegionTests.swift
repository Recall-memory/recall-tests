import CoreGraphics
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private func listedImageTool(_ server: any VisualEndpoint) async throws -> NSDictionary {
    let listed = try await visualRPC(server, method: "tools/list").reply["result"]
    let tools = try #require((listed as? [String: Any])?["tools"] as? [NSDictionary])
    let names = tools.compactMap { $0["name"] as? String }
    #expect(names == MCPTools.names + ["get_screen_image", "check_screen_image_access"])
    return try #require(tools.first { $0["name"] as? String == "get_screen_image" })
}

private func plain(_ value: JSONValue) throws -> NSDictionary {
    let data = try JSONEncoder().encode(value)
    return try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
}

struct MCPVisualRegionTests {
    @Test func aRegionIsFourWholeThousandthsInsideTheScreen() throws {
        let region = try #require(VisualRegion("300,300,400,400"))
        #expect(region == VisualRegion(left: 300, top: 300, width: 400, height: 400))
        #expect(region.text == "300,300,400,400")
        #expect(VisualRegion("0,500,1000,500")?.text == "0,500,1000,500")
        #expect(VisualRegion("293,293,707,707")?.text == "293,293,707,707")
        #expect(VisualRegion("990,990,10,10") != nil)
        let refused = [
            "", "300,300,400", "300,300,400,400,1", "300, 300,400,400", " 300,300,400,400",
            "0300,300,400,400", "-1,300,400,400", "300,300,400.0,400", "300,300,4e2,400",
            "300,300,9,400", "300,300,400,9", "601,300,400,400", "300,601,400,400",
            "0,0,1001,1000", "0,0,10000,10", "300;300;400;400", "a,b,c,d", "300,300,400,",
            "0,0,1000,1000", "0,0,1000,999", "0,0,1000,501", "0,0,501,1000", "0,0,708,707",
        ]
        for text in refused {
            #expect(VisualRegion(text) == nil, "\(text)")
        }
        #expect(VisualRegion(left: 0, top: 0, width: 10, height: 10) != nil)
        #expect(VisualRegion(left: -1, top: 0, width: 10, height: 10) == nil)
        #expect(VisualRegion(left: 991, top: 0, width: 10, height: 10) == nil)
        #expect(VisualRegion(left: 0, top: 0, width: Int.max, height: 10) == nil)
    }

    @Test func aRegionCoversAtMostHalfTheScreenToTheExactThousandth() throws {
        #expect(VisualRegion.largestArea == 500_000)
        for width in [10, 499, 500, 501, 625, 626, 707, 708, 800, 999, 1000] {
            let tallest = min(VisualRegion.whole, VisualRegion.largestArea / width)
            let fits = VisualRegion(left: 0, top: 0, width: width, height: tallest)
            #expect(fits != nil, "\(width) by \(tallest)")
            #expect(width * tallest <= 500_000, "\(width) by \(tallest)")
            let over = VisualRegion(left: 0, top: 0, width: width, height: tallest + 1)
            #expect(over == nil, "\(width) by \(tallest + 1)")
            let turned = VisualRegion(left: 0, top: 0, width: tallest, height: width)
            #expect(turned != nil, "\(tallest) by \(width)")
        }
        #expect(VisualRegion("0,0,625,800") != nil)
        #expect(VisualRegion("0,0,626,800") == nil)
        #expect(VisualRegion("0,0,625,801") == nil)
        #expect(VisualRegion("375,200,625,800") != nil)
        #expect(VisualRegion("376,200,625,800") == nil)
    }

    @Test func aCropCoversTheAskedPartInWholeNativePixelsAndStaysInsideTheFrame() throws {
        let region = try #require(VisualRegion("300,300,400,400"))
        let crop = try #require(VisualCrop(region: region, frameWidth: 1920, frameHeight: 1200))
        #expect(crop.rect == CGRect(x: 576, y: 360, width: 768, height: 480))
        #expect(crop.unit == CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4))

        let uneven = try #require(VisualRegion("350,400,400,300"))
        let offCentre = try #require(
            VisualCrop(region: uneven, frameWidth: 1920, frameHeight: 1200)
        )
        #expect(offCentre.rect == CGRect(x: 672, y: 480, width: 768, height: 360))
        #expect(offCentre.unit == CGRect(x: 0.35, y: 0.4, width: 0.4, height: 0.3))

        for (text, rect) in [
            ("0,0,500,1000", CGRect(x: 0, y: 0, width: 960, height: 1200)),
            ("0,0,1000,500", CGRect(x: 0, y: 0, width: 1920, height: 600)),
            ("375,200,625,800", CGRect(x: 720, y: 240, width: 1200, height: 960)),
        ] {
            let asked = try #require(VisualRegion(text))
            let cut = try #require(VisualCrop(region: asked, frameWidth: 1920, frameHeight: 1200))
            #expect(cut.rect == rect, "\(text)")
            #expect(cut.width * cut.height * 2 == 1920 * 1200, "\(text)")
        }

        let thirds = try #require(VisualRegion("333,333,333,333"))
        let outward = try #require(VisualCrop(region: thirds, frameWidth: 1920, frameHeight: 1200))
        #expect(outward.rect == CGRect(x: 639, y: 399, width: 640, height: 401))

        for width in [7, 320, 1919, 1920, 3456] {
            for text in ["0,0,1000,500", "990,990,10,10", "1,1,707,707", "500,0,500,1000"] {
                let asked = try #require(VisualRegion(text))
                let cut = try #require(
                    VisualCrop(region: asked, frameWidth: width, frameHeight: 1200)
                )
                #expect(cut.left >= 0 && cut.width >= 1, "\(text) of \(width)")
                #expect(cut.left + cut.width <= width, "\(text) of \(width)")
                #expect(cut.top + cut.height <= 1200, "\(text) of \(width)")
                #expect(
                    Double(cut.left) <= Double(asked.left * width) / 1000
                        && Double(cut.left + cut.width)
                            >= Double((asked.left + asked.width) * width) / 1000,
                    "\(text) of \(width)"
                )
            }
        }
        let frameSize = CGSize(width: 1920, height: 1200)
        #expect(crop.isUpright(size: frameSize, transform: .identity))
        #expect(!crop.isUpright(size: frameSize, transform: CGAffineTransform(rotationAngle: .pi)))
        #expect(!crop.isUpright(size: frameSize, transform: CGAffineTransform(scaleX: 1, y: -1)))
        #expect(!crop.isUpright(size: CGSize(width: 1200, height: 1920), transform: .identity))
        #expect(!crop.isUpright(size: CGSize(width: 1440, height: 900), transform: .identity))

        let half = try #require(VisualRegion("500,0,500,1000"))
        #expect(VisualCrop(region: half, frameWidth: 2, frameHeight: 1200) != nil)
        #expect(VisualCrop(region: half, frameWidth: 1, frameHeight: 1200) == nil)
        #expect(VisualCrop(region: region, frameWidth: 0, frameHeight: 1200) == nil)
        #expect(VisualCrop(region: region, frameWidth: 1920, frameHeight: -1) == nil)
        #expect(VisualCrop(region: region, frameWidth: 7680, frameHeight: 4320) != nil)
        #expect(VisualCrop(region: region, frameWidth: 7681, frameHeight: 4320) == nil)
    }

    @Test func aStillAndARequestBuiltWithoutARegionStillCompileAndCarryNone() throws {
        let still = VisualStill(
            frameID: 1,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            displayID: 1,
            appName: "Sketch",
            image: Data([0xFF, 0xD8]),
            mimeType: VisualJPEG.mimeType,
            width: 1,
            height: 1,
            sha256: String(repeating: "0", count: 64)
        )
        let recipient = VisualRecipient(
            client: VisualClient(kind: "t3", launcher: TestTrust.launcherIdentity),
            registration: UUID(),
            session: UUID()
        )
        let pending = VisualPending(
            attempt: UUID(),
            recipient: recipient,
            ask: .instant(still.capturedAt),
            display: nil,
            candidates: [still.frameID],
            reviewUntil: still.capturedAt
        )
        #expect(still.crop == nil && pending.region == nil)
        #expect(VisualApprovedStill(still).crop == nil)
    }

    @Test func withRegionsOffTheToolIsUnchangedAndRegionIsAnUnknownParameter() async throws {
        let board = try await RegionBoard.make(regions: false)
        defer { board.remove() }
        let server = board.server()

        #expect(VisualTool.definition(regions: false) == VisualTool.definition)
        #expect(try await listedImageTool(server) == plain(VisualTool.definition))
        let refused = try await screenImage(
            server,
            ["at": board.at(2), "display": 1, "region": RegionBoard.region]
        )
        #expect(refused.isError)
        #expect(refused.images.isEmpty)
        #expect(
            refused.text == "Unknown parameter region. Allowed: at, since, until, display, request."
        )
        let region = try #require(VisualRegion(RegionBoard.region))
        let direct = board.gate.request(
            .instant(board.start.addingTimeInterval(2)),
            display: 1,
            candidates: board.frames.compactMap(\.id),
            region: region,
            reservation: board.gate.reserve(on: board.connection)
        )
        #expect(direct == nil)

        let pending = try await board.ask(server, ["at": board.at(2), "display": 1])
        #expect(board.asked.value.count == 1)
        #expect(pending.region == nil)
        let part = try await board.preview(pending, region: region).get()
        #expect(board.approve(pending, VisualApprovedStill(part)) == .outsideLimits)
        let whole = try await board.preview(pending, region: nil).get()
        #expect(whole.crop == nil)
        #expect(recorded(board.approve(pending, VisualApprovedStill(whole))))
        let reply = try await board.fetch(server, pending)
        #expect(reply.images == [whole.image])
        #expect(reply.stills.first?["region"] == nil)
    }

    @Test func withRegionsOnTheListingGainsRegionAndAFullStillIsUnchanged() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()

        let tool = try await listedImageTool(server)
        let before = try plain(VisualTool.definition)
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(
            Set(properties.keys)
                == ["at", "since", "until", "display", "request", "endpoints", "region"]
        )
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect((properties["region"] as? [String: Any])?["type"] as? String == "string")
        #expect(tool["name"] as? String == VisualTool.name)
        #expect(tool["annotations"] as? NSDictionary == before["annotations"] as? NSDictionary)
        let description = try #require(tool["description"] as? String)
        let earlier = try #require(before["description"] as? String)
        #expect(description.hasPrefix(earlier) && description != earlier)

        let pending = try await board.ask(server, ["at": board.at(2)])
        #expect(pending.region == nil)
        let whole = try await board.preview(pending, region: nil).get()
        #expect(whole.crop == nil)
        #expect(whole.width == 320 && whole.height == 192)
        #expect(recorded(board.approve(pending, VisualApprovedStill(whole))))
        let reply = try await board.fetch(server, pending)
        #expect(reply.images == [whole.image])
        let keys: Set = ["capturedAt", "offsetMs", "display", "mimeType", "width", "height"]
        let still = try #require(reply.stills.first)
        #expect(Set(still.keys) == keys)
    }

    @Test func aRegionNeedsOneExactTimeOnANamedDisplay() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = RegionBoard.region
        let needs: [[String: Any]] = [
            ["at": board.at(2), "region": region],
            ["since": board.at(0), "until": board.at(3), "display": 1, "region": region],
            ["since": board.at(0), "until": board.at(3), "region": region],
            ["request": UUID().uuidString, "region": region],
        ]
        for arguments in needs {
            let reply = try await screenImage(server, arguments)
            #expect(reply.isError && reply.images.isEmpty, "\(arguments.keys.sorted())")
            #expect(reply.text == VisualTool.regionNeeds, "\(arguments.keys.sorted())")
        }
        let shapes: [Any] = [
            "300,300,400", "601,300,400,400", "0300,300,400,400", "300,300,5,400",
            " 300,300,400,400", "0,0,1000,1000", "0,0,1000,501", "", 300, true,
        ]
        for shape in shapes {
            let reply = try await screenImage(
                server,
                ["at": board.at(2), "display": 1, "region": shape]
            )
            #expect(reply.isError && reply.images.isEmpty, "\(shape)")
            #expect(reply.text == VisualTool.regionRules, "\(shape)")
        }
        let unknown = try await screenImage(
            server,
            ["at": board.at(2), "display": 1, "region": region, "crop": region]
        )
        #expect(unknown.isError && unknown.text.hasPrefix("Unknown parameter crop."))
        let parsed = try #require(VisualRegion(region))
        let frames = board.frames.compactMap(\.id)
        let overInterval = board.gate.request(
            .interval(since: board.start, until: board.start.addingTimeInterval(3)),
            display: 1,
            candidates: frames,
            region: parsed,
            reservation: board.gate.reserve(on: board.connection)
        )
        let onAnyDisplay = board.gate.request(
            .instant(board.start.addingTimeInterval(2)),
            display: nil,
            candidates: frames,
            region: parsed,
            reservation: board.gate.reserve(on: board.connection)
        )
        #expect(overInterval == nil && onAnyDisplay == nil)

        let pending = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": region]
        )
        #expect(board.asked.value.count == 1)
        #expect(pending.region == VisualRegion(region))
        #expect(pending.display == 1)
        #expect(pending.ask == .instant(board.start.addingTimeInterval(2)))
        let newest = try #require(board.frames.last?.id)
        #expect(pending.candidates == [newest])
    }

    @Test func anApprovedRegionIsFetchedOnceWithItsExactBytes() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))

        let pending = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": RegionBoard.region]
        )
        let whole = try await board.preview(pending, region: nil).get()
        let part = try await board.preview(pending, region: region).get()
        let again = try await board.preview(pending, region: region).get()
        let crop = try #require(part.crop)
        #expect(part == again)
        #expect(crop == VisualCrop(region: region, frameWidth: 320, frameHeight: 192))
        #expect(crop.rect == CGRect(x: 112, y: 76, width: 128, height: 59))
        #expect(part.width == 128 && part.height == 59)
        #expect(part.sha256 != whole.sha256)
        #expect(part.sha256 == visualDigest(part.image))
        #expect(part.frameID == whole.frameID && part.capturedAt == whole.capturedAt)
        let strict = try #require(StrictJPEG(part.image))
        #expect(strict.width == 128 && strict.height == 59)

        #expect(recorded(board.approve(pending, VisualApprovedStill(part))))
        let reply = try await board.fetch(server, pending)
        #expect(!reply.isError)
        #expect(reply.images == [part.image])
        let still = try #require(reply.stills.first)
        #expect(still["width"] as? Int == 128)
        #expect(still["height"] as? Int == 59)
        #expect(still["display"] as? Int == 1)
        #expect(still["capturedAt"] as? String == board.at(2))
        let disclosed = try #require(still["region"] as? [String: Any])
        #expect(disclosed["asked"] as? String == RegionBoard.region)
        #expect(disclosed["left"] as? Int == 112)
        #expect(disclosed["top"] as? Int == 76)
        #expect(disclosed["width"] as? Int == 128)
        #expect(disclosed["height"] as? Int == 59)
        #expect(disclosed["frameWidth"] as? Int == 320)
        #expect(disclosed["frameHeight"] as? Int == 192)
        #expect(disclosed["native"] as? Bool == true)
        #expect(disclosed["note"] as? String == VisualTool.regionNote)
        #expect(board.gate.status(attempt: pending.attempt) == .delivered)

        let second = try await board.fetch(server, pending)
        #expect(second.isUnavailable)
        #expect(!board.hasPlaintextMedia)
    }

    @Test func theFullStillIsNeverApprovedOrSentInPlaceOfARegion() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))
        let other = try #require(VisualRegion("0,0,400,400"))

        let pending = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": RegionBoard.region]
        )
        let whole = try await board.preview(pending, region: nil).get()
        let elsewhere = try await board.preview(pending, region: other).get()
        let part = try await board.preview(pending, region: region).get()
        #expect(board.approve(pending, VisualApprovedStill(whole)) == .outsideLimits)
        #expect(board.approve(pending, VisualApprovedStill(elsewhere)) == .outsideLimits)
        let unbound = VisualApprovedStill(
            frameID: part.frameID,
            displayID: part.displayID,
            capturedAt: part.capturedAt,
            sha256: part.sha256
        )
        #expect(board.approve(pending, unbound) == .outsideLimits)
        #expect(board.gate.status(attempt: pending.attempt) == .awaiting)
        let waiting = try await board.fetch(server, pending)
        #expect(waiting.isAwaiting)
        board.gate.decline(attempt: pending.attempt)
        #expect(try await board.fetch(server, pending).isUnavailable)

        let full = try await board.ask(server, ["at": board.at(2), "display": 1])
        #expect(board.approve(full, VisualApprovedStill(part)) == .outsideLimits)
        #expect(try await board.fetch(server, full).isAwaiting)
    }

    @Test func aRegionApprovalCannotBeMovedToOtherCoordinatesAfterThePreview() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))
        let twin = try #require(VisualRegion("351,401,399,299"))
        let other = try #require(VisualRegion("0,0,400,400"))
        let ask: [String: Any] = ["at": board.at(2), "display": 1, "region": RegionBoard.region]

        let pending = try await board.ask(server, ask)
        let part = try await board.preview(pending, region: region).get()
        let samePixels = try await board.preview(pending, region: twin).get()
        #expect(samePixels.crop?.rect == part.crop?.rect)
        #expect(samePixels.image == part.image && samePixels.sha256 == part.sha256)
        #expect(samePixels.crop != part.crop)
        #expect(board.approve(pending, VisualApprovedStill(samePixels)) == .outsideLimits)

        let earlierID = try #require(board.frames.first?.id)
        #expect(earlierID != part.frameID)
        let earlier = try await board.queries().visualPreview(
            frameID: earlierID,
            region: region,
            origin: board.witness
        ).get()
        #expect(earlier.crop == part.crop && earlier.sha256 != part.sha256)
        #expect(board.approve(pending, VisualApprovedStill(earlier)) == .outsideLimits)
        #expect(board.gate.status(attempt: pending.attempt) == .awaiting)

        let elsewhere = try await board.preview(pending, region: other).get()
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

        let first = try await board.ask(server, ask)
        #expect(recorded(board.approve(first, VisualApprovedStill(part))))
        let second = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": other.text]
        )
        #expect(second.region == other)
        #expect(board.gate.status(attempt: first.attempt) == .cancelled)
        #expect(try await board.fetch(server, first).isUnavailable)
        #expect(board.approve(second, VisualApprovedStill(part)) == .outsideLimits)
        #expect(try await board.fetch(server, second).isAwaiting)
        #expect(recorded(board.approve(second, VisualApprovedStill(elsewhere))))
        let reply = try await board.fetch(server, second)
        #expect(reply.images == [elsewhere.image])
        let disclosed = try #require(reply.stills.first?["region"] as? [String: Any])
        #expect(disclosed["asked"] as? String == other.text)
        #expect(board.gate.status(attempt: second.attempt) == .delivered)
    }

    @Test func aLargerRegionIsRefusedAndNeverShrunkToFit() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()

        for tooLarge in ["0,0,1000,501", "0,0,501,1000", "0,0,708,707", "0,0,1000,1000"] {
            let reply = try await screenImage(
                server,
                ["at": board.at(2), "display": 1, "region": tooLarge]
            )
            #expect(reply.isError && reply.images.isEmpty, "\(tooLarge)")
            #expect(reply.text == VisualTool.regionRules, "\(tooLarge)")
            #expect(reply.request == nil, "\(tooLarge)")
        }

        let pending = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": "0,0,1000,500"]
        )
        #expect(board.asked.value.count == 1)
        #expect(pending.region?.text == "0,0,1000,500")
        let half = try await board.preview(pending, region: pending.region).get()
        #expect(half.crop?.rect == CGRect(x: 0, y: 0, width: 320, height: 96))
        #expect(half.width == 320 && half.height == 96)
        #expect(recorded(board.approve(pending, VisualApprovedStill(half))))
        let reply = try await board.fetch(server, pending)
        #expect(reply.images == [half.image])
        let disclosed = try #require(reply.stills.first?["region"] as? [String: Any])
        #expect(disclosed["asked"] as? String == "0,0,1000,500")
        #expect(disclosed["width"] as? Int == 320)
        #expect(disclosed["height"] as? Int == 96)
        #expect(disclosed["frameHeight"] as? Int == 192)

        let smaller = try await board.ask(
            server,
            ["at": board.at(2), "display": 1, "region": "0,0,1000,400"]
        )
        #expect(smaller.attempt != pending.attempt)
        #expect(board.approve(smaller, VisualApprovedStill(half)) == .outsideLimits)
        #expect(try await board.fetch(server, smaller).isAwaiting)
    }

    @Test func aRegionApprovalIsBoundToItsFrameSizeBytesAndTime() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))
        let ask: [String: Any] = ["at": board.at(2), "display": 1, "region": RegionBoard.region]

        let resized = try await board.ask(server, ask)
        let part = try await board.preview(resized, region: region).get()
        let wrongSize = VisualApprovedStill(
            frameID: part.frameID,
            displayID: part.displayID,
            capturedAt: part.capturedAt,
            sha256: part.sha256,
            crop: VisualCrop(region: region, frameWidth: 640, frameHeight: 384)
        )
        #expect(recorded(board.approve(resized, wrongSize)))
        let first = try await board.fetch(server, resized)
        #expect(first.isUnavailable)
        #expect(board.gate.status(attempt: resized.attempt) == .failed)

        let forged = try await board.ask(server, ask)
        let wrongBytes = VisualApprovedStill(
            frameID: part.frameID,
            displayID: part.displayID,
            capturedAt: part.capturedAt,
            sha256: String(repeating: "0", count: 64),
            crop: part.crop
        )
        #expect(recorded(board.approve(forged, wrongBytes)))
        #expect(try await board.fetch(server, forged).isUnavailable)
        #expect(board.gate.status(attempt: forged.attempt) == .failed)

        try await board.expectNoOffer(
            server,
            ["at": board.at(6), "display": 1, "region": RegionBoard.region]
        )
        let late = try board.emptyAttempt(at: 6)
        #expect(late.candidates.isEmpty)
        #expect(board.approve(late, VisualApprovedStill(part)) == .outsideLimits)
        #expect(try await board.fetch(server, late).isAwaiting)

        let control = try await board.part(ask)
        #expect(control.reply.images == [part.image])
    }

    @Test func aRegionSkipsNoneOfTheFullStillChecks() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let server = board.server()
        let region = try #require(VisualRegion(RegionBoard.region))
        let ask: [String: Any] = ["at": board.at(2), "display": 1, "region": RegionBoard.region]

        let unproven = try await board.ask(server, ask)
        let offered = try await board.preview(unproven, region: region).get()
        try board.origin.fallback.update { $0 = .unproven }
        #expect(try await board.preview(unproven, region: region) == .failure(.unprovenOrigin))
        #expect(try await board.preview(unproven, region: nil) == .failure(.unprovenOrigin))
        try await board.expectNoOffer(server, ask)
        let unseen = try board.emptyAttempt()
        #expect(unseen.candidates.isEmpty)
        try board.origin.fallback.update { $0 = TestOrigin.witnessed }
        #expect(unseen.region == region && unseen.display == offered.displayID)
        #expect(board.approve(unseen, VisualApprovedStill(offered)) == .outsideLimits)

        try VisualFixture.configure(
            #"{"claudeHiddenBundleIDs":["example.sketch"]}"#,
            in: board.folder
        )
        let hiddenPart = try await board.preview(unproven, region: region)
        let hiddenWhole = try await board.preview(unproven, region: nil)
        #expect(hiddenPart == .failure(.hidden))
        #expect(hiddenWhole == .failure(.hidden))
        try VisualFixture.configure("{}", in: board.folder)

        let changed = try await board.ask(server, ask)
        let part = try await board.preview(changed, region: region).get()
        #expect(recorded(board.approve(changed, VisualApprovedStill(part))))
        try board.origin.fallback.update { $0 = .unproven }
        #expect(try await board.fetch(server, changed).isUnavailable)
        #expect(board.gate.status(attempt: changed.attempt) == .failed)
        try board.origin.fallback.update { $0 = TestOrigin.witnessed }

        let locked = try await board.ask(server, ask)
        #expect(recorded(board.approve(locked, VisualApprovedStill(part))))
        board.locked.update { $0 = true }
        #expect(try await board.fetch(server, locked).isUnavailable)
        board.locked.update { $0 = false }
        #expect(try await board.fetch(server, locked).isUnavailable)

        try await board.expectNoOffer(
            server,
            ["at": board.at(2), "display": 2, "region": RegionBoard.region]
        )
        let elsewhere = try board.emptyAttempt(display: 2)
        #expect(elsewhere.candidates.isEmpty)
        #expect(elsewhere.display == 2)
        #expect(board.approve(elsewhere, VisualApprovedStill(part)) == .outsideLimits)
        let otherDisplay = try #require(
            board.gate.request(
                .instant(board.start.addingTimeInterval(2)),
                display: 2,
                candidates: [part.frameID],
                region: region,
                reservation: board.gate.reserve(on: board.connection)
            )
        )
        #expect(board.approve(otherDisplay, VisualApprovedStill(part)) == .outsideLimits)
        let sameDisplay = try #require(
            board.gate.request(
                .instant(board.start.addingTimeInterval(2)),
                display: 1,
                candidates: [part.frameID],
                region: region,
                reservation: board.gate.reserve(on: board.connection)
            )
        )
        #expect(recorded(board.approve(sameDisplay, VisualApprovedStill(part))))

        let control = try await board.part(ask)
        #expect(control.reply.images == [part.image])

        let two = try await RegionBoard.make(displays: [1, 2])
        defer { two.remove() }
        let shared = try await two.part(ask)
        #expect(shared.still.displayID == 1)
        #expect(shared.reply.images == [shared.still.image])
        try await two.expectNoOffer(two.server(), ["at": two.at(2), "display": 3])
        let asked = two.start.addingTimeInterval(2)
        let shown = two.frames.last { $0.displayID == 1 && $0.capturedAt == asked }
        let shownID = try #require(shown?.id)
        let own = await two.queries().visualPreview(
            frameID: shownID,
            region: region,
            origin: two.witness
        )
        #expect(try own.get().displayID == 1)
    }

    @Test func aFixedReaderGetsTheSmallCodeFromANativeRegionAndNotFromTheFullStill()
        async throws
    {
        let board = try await RegionBoard.make(width: 1920, height: 1200)
        defer { board.remove() }
        let server = board.server()
        let code = RegionBoard.codes[1]
        let cell = Double(RegionBoard.cell)

        let full = try await board.part(["at": board.at(2), "display": 1])
        #expect(full.still.crop == nil)
        #expect(full.still.width == 768 && full.still.height == 480)
        #expect(full.reply.images == [full.still.image])
        let scaled = try #require(RegionPixels(jpeg: full.still.image))
        let shrink = Double(scaled.width) / 1920
        let blurred = scaled.code(
            left: Double(RegionBoard.codeLeft) * shrink,
            top: Double(RegionBoard.codeTop) * shrink,
            cell: cell * shrink,
            count: code.count
        )
        #expect(blurred != code)

        let asked: [String: Any] = ["at": board.at(2), "display": 1, "region": RegionBoard.region]
        let part = try await board.part(asked)
        let crop = try #require(part.still.crop)
        #expect(crop.rect == CGRect(x: 672, y: 480, width: 768, height: 360))
        #expect(part.still.width == 768 && part.still.height == 360)
        #expect(part.reply.images == [part.still.image])
        #expect(part.still.image.count <= VisualJPEG.byteLimit)
        #expect(part.reply.bytes < 1_048_576)
        let strict = try #require(StrictJPEG(part.still.image))
        #expect(strict.width == 768 && strict.height == 360)
        let disclosed = try #require(part.reply.stills.first?["region"] as? [String: Any])
        #expect(disclosed["native"] as? Bool == true)
        #expect(disclosed["frameWidth"] as? Int == 1920)
        #expect(disclosed["frameHeight"] as? Int == 1200)
        let native = try #require(RegionPixels(jpeg: part.still.image))
        let read = native.code(
            left: Double(RegionBoard.codeLeft - crop.left),
            top: Double(RegionBoard.codeTop - crop.top),
            cell: cell,
            count: code.count
        )
        #expect(read == code)

        let earlier = try await board.part(
            ["at": board.at(0), "display": 1, "region": RegionBoard.region]
        )
        let first = try #require(RegionPixels(jpeg: earlier.still.image))
        let other = first.code(
            left: Double(RegionBoard.codeLeft - crop.left),
            top: Double(RegionBoard.codeTop - crop.top),
            cell: cell,
            count: code.count
        )
        #expect(other == RegionBoard.codes[0])

        let below = RegionBoard.codeTop + 60
        let inPart = try #require(native.darkBounds(below: below - crop.top))
        let inFull = try #require(scaled.darkBounds(below: Int(Double(below) * shrink)))
        let outline = CGRect(
            x: crop.unit.minX * Double(scaled.width),
            y: crop.unit.minY * Double(scaled.height),
            width: crop.unit.width * Double(scaled.width),
            height: crop.unit.height * Double(scaled.height)
        )
        #expect(outline.insetBy(dx: -1, dy: -1).contains(inFull))
        let mapped = CGRect(
            x: (inPart.minX + Double(crop.left)) * shrink,
            y: (inPart.minY + Double(crop.top)) * shrink,
            width: inPart.width * shrink,
            height: inPart.height * shrink
        )
        #expect(abs(mapped.minX - inFull.minX) <= 2 && abs(mapped.maxX - inFull.maxX) <= 2)
        #expect(abs(mapped.minY - inFull.minY) <= 2 && abs(mapped.maxY - inFull.maxY) <= 2)
        let corner = try #require(VisualRegion("0,0,250,250"))
        let away = try #require(VisualCrop(region: corner, frameWidth: 1920, frameHeight: 1200))
        #expect(!away.unit.contains(CGPoint(x: inFull.midX / 768, y: inFull.midY / 480)))

        let wide = try await board.part(
            ["at": board.at(2), "display": 1, "region": "0,0,1000,500"]
        )
        #expect(wide.still.width == 768 && wide.still.height == 240)
        #expect(wide.still.crop?.rect == CGRect(x: 0, y: 0, width: 1920, height: 600))
        let scaledDown = try #require(wide.reply.stills.first?["region"] as? [String: Any])
        #expect(scaledDown["native"] as? Bool == false)
        #expect(scaledDown["width"] as? Int == 1920)
        #expect(!board.hasPlaintextMedia)
    }
}
