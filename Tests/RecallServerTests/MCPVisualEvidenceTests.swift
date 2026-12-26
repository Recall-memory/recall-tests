import CoreGraphics
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private enum SampleFolder {
    static let url = ProcessInfo.processInfo.environment["RECALL_VISUAL_SAMPLE_DIR"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }

    static func write(_ name: String, _ value: Any, prefix: String = "") throws {
        guard let url else { return }
        let json = try JSONSerialization.data(
            withJSONObject: value,
            options: [.prettyPrinted, .sortedKeys]
        )
        try (Data(prefix.utf8) + json).write(to: url.appendingPathComponent(name))
    }
}

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
    )
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

private func milliseconds(_ work: () async throws -> Void) async rethrows -> Double {
    let clock = ContinuousClock()
    let started = clock.now
    try await work()
    let elapsed = clock.now - started
    return Double(elapsed.components.seconds) * 1_000
        + Double(elapsed.components.attoseconds) / 1e15
}

private func toolText(_ server: any VisualEndpoint, _ name: String, _ arguments: [String: Any])
    async throws -> String
{
    let reply = try await visualRPC(
        server,
        method: "tools/call",
        params: ["name": name, "arguments": arguments]
    ).reply
    let content = (reply["result"] as? [String: Any])?["content"] as? [[String: Any]]
    return try #require(content?.first?["text"] as? String)
}

private struct SourceCase {
    let name: String
    let expected: VisualWithheld
    var displays: [UInt32] = [1]
    var config: String?
    let moments: (Date) -> [Moment]
}

private func seen(_ start: Date, from: TimeInterval = -1, until: TimeInterval? = 9) -> Moment {
    VisualFixture.moment(
        at: start.addingTimeInterval(from),
        until: until.map(start.addingTimeInterval)
    )
}

struct MCPVisualEvidenceTests {
    @Test func aFrameWithoutAProvenSafeSourceIsWithheld() async throws {
        let cases = [
            SourceCase(name: "no source", expected: .sourceMissing) { _ in [] },
            SourceCase(name: "app change", expected: .unprovenApp) { start in
                [
                    seen(start),
                    VisualFixture.moment(
                        at: start.addingTimeInterval(3),
                        until: start.addingTimeInterval(3.5),
                        bundleID: "example.mail"
                    ),
                ]
            },
            SourceCase(name: "unknown app", expected: .unprovenApp) { start in
                [
                    VisualFixture.moment(
                        at: start.addingTimeInterval(-1),
                        until: start.addingTimeInterval(9),
                        bundleID: ""
                    )
                ]
            },
            SourceCase(name: "not seen", expected: .unprovenApp) { start in
                [seen(start, from: -100, until: nil)]
            },
            SourceCase(name: "seen only before", expected: .unprovenApp) { start in
                [seen(start, until: 1.5)]
            },
            SourceCase(name: "seen only after", expected: .unprovenApp) { start in
                [seen(start, from: 2.5)]
            },
            SourceCase(name: "two displays", expected: .otherDisplay, displays: [1, 2]) { start in
                [seen(start)]
            },
            SourceCase(name: "password prompt", expected: .protected) { start in
                [
                    VisualFixture.moment(
                        at: start.addingTimeInterval(-1),
                        until: start.addingTimeInterval(9),
                        bundleID: "com.apple.SecurityAgent"
                    )
                ]
            },
            SourceCase(name: "password app", expected: .protected) { start in
                [
                    VisualFixture.moment(
                        at: start.addingTimeInterval(-1),
                        until: start.addingTimeInterval(9),
                        bundleID: "com.lastpass.lastpassmacdesktop"
                    )
                ]
            },
            SourceCase(
                name: "private window",
                expected: .protected,
                config: #"{"recordPrivateWindows":true}"#
            ) { start in
                [
                    VisualFixture.moment(
                        at: start.addingTimeInterval(-1),
                        until: start.addingTimeInterval(9),
                        title: "Canvas - Private Browsing"
                    )
                ]
            },
            SourceCase(name: "password helper", expected: .protected) { start in
                [
                    VisualFixture.moment(
                        at: start.addingTimeInterval(-1),
                        until: start.addingTimeInterval(9),
                        bundleID: "com.apple.Passwords.MenuBarExtra"
                    )
                ]
            },
        ]

        for test in cases {
            let fixture = try await VisualFixture.make(
                displays: test.displays,
                moments: test.moments
            )
            defer { fixture.remove() }
            if let config = test.config { try fixture.configure(config) }
            let frame = try #require(
                fixture.frames.first {
                    $0.displayID == 1 && $0.capturedAt == fixture.start.addingTimeInterval(2)
                }
            )
            let preview = try await fixture.preview(frame)
            #expect(preview == .failure(test.expected), "\(test.name)")
            try fixture.approve(frame, as: .forge)
            let reply = try await screenImage(try fixture.server(), ["at": fixture.at(2)])
            #expect(reply.isUnavailable, "\(test.name)")
            #expect(fixture.opens.value == 0, "\(test.name)")
            #expect(await fixture.user.eventually { $0.open.isEmpty }, "\(test.name)")
            #expect(!fixture.hasPlaintextMedia, "\(test.name)")
        }
    }

    @Test func aQuietSecondDisplayStillCountsAsAnotherDisplay() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let id = try #require(frame.id)
        #expect(try await fixture.preview(frame).get().frameID == id)

        await SyntheticVideo.record(
            database: fixture.database,
            mediaFiles: VisualFixture.media(fixture.folder, fixture.mediaKey),
            dataDirectory: fixture.folder,
            start: fixture.start.addingTimeInterval(-1_800),
            displayID: 2,
            count: 2
        )

        let preview = try await fixture.preview(frame)
        #expect(preview == .failure(.otherDisplay))
        try fixture.approve(frame, as: .forge)
        #expect(try await screenImage(try fixture.server(), ["at": fixture.at(2)]).isUnavailable)
        #expect(fixture.opens.value == 0)
    }

    @Test func craftedFrameRowsAreWithheld() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let real = fixture.frames[1]
        let video = fixture.database.video
        func segment(bytes: Int, from: TimeInterval, to: TimeInterval) throws -> Int64 {
            let saved = try video.insertSegment(
                VideoSegment(
                    displayID: 1,
                    file: "media/video/crafted-\(bytes).mov.enc",
                    startedAt: fixture.start.addingTimeInterval(from),
                    endedAt: fixture.start.addingTimeInterval(to),
                    bytes: bytes,
                    width: 320,
                    height: 192
                )
            )
            return try #require(saved.id)
        }
        func preview(_ frame: FrameRecord) async throws -> Result<VisualStill, VisualWithheld> {
            let id = try #require(try video.insertFrame(frame).id)
            return await fixture.queries().visualPreview(frameID: id, origin: fixture.origin)
        }

        try fixture.database.moments.insert(
            VisualFixture.moment(at: fixture.start.addingTimeInterval(-500), until: nil)
        )
        let old = try #require(
            try fixture.database.moments.rowID(atOrBefore: fixture.start.addingTimeInterval(-400))
        )
        let strayLink = try await preview(
            FrameRecord(
                capturedAt: fixture.start.addingTimeInterval(3),
                displayID: 1,
                videoSegmentID: segment(bytes: 10, from: 0, to: 8),
                offsetMilliseconds: 3_000,
                momentRowID: old
            )
        )
        #expect(strayLink == .failure(.sourceAmbiguous))

        let large = try await preview(
            FrameRecord(
                capturedAt: fixture.start.addingTimeInterval(5),
                displayID: 1,
                videoSegmentID: segment(
                    bytes: RecallQueries.visualSegmentByteLimit + 1,
                    from: 0,
                    to: 8
                ),
                offsetMilliseconds: 5_000,
                momentRowID: real.momentRowID
            )
        )
        #expect(large == .failure(.tooLarge))

        let twin = try await preview(
            FrameRecord(
                capturedAt: real.capturedAt,
                displayID: 1,
                videoSegmentID: segment(bytes: 11, from: 0, to: 8),
                offsetMilliseconds: 2_000,
                momentRowID: real.momentRowID
            )
        )
        #expect(twin == .failure(.sourceAmbiguous))
        let original = try await fixture.preview(real)
        #expect(original == .failure(.sourceAmbiguous))
        #expect(!fixture.hasPlaintextMedia)
    }

    @Test func spokenAndSilentMomentsCompareWithAndWithoutAStill() async throws {
        let fixture = try await VisualFixture.make { start in
            [
                VisualFixture.moment(
                    at: start.addingTimeInterval(-1),
                    until: start.addingTimeInterval(3),
                    title: "Palette",
                    text: "color swatches"
                ),
                VisualFixture.moment(
                    at: start.addingTimeInterval(3.2),
                    until: start.addingTimeInterval(9),
                    title: "Palette",
                    text: "color swatches"
                ),
            ]
        }
        defer { fixture.remove() }
        try fixture.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: fixture.start.addingTimeInterval(1.5),
                endedAt: fixture.start.addingTimeInterval(2.5),
                speaker: "You",
                text: "move that one to the left"
            )
        )
        let server = try fixture.server()
        let span = ["since": fixture.at(-2), "until": fixture.at(8)]

        let transcript = try await toolText(server, "get_transcript", span)
        #expect(transcript.contains("move that one to the left"))
        let spokenWithout = try await screenImage(server, ["at": fixture.at(2)])
        #expect(spokenWithout.isUnavailable)
        try fixture.approve(fixture.frames[1])
        let spokenWith = try await screenImage(server, ["at": fixture.at(2)])
        #expect(spokenWith.images.count == 1)
        #expect(spokenWith.stills.first?["speech"] == nil)
        for unshown in ["move that one", "You", fixture.at(1.5), fixture.at(2.5), "Sketch"] {
            #expect(!spokenWith.text.contains(unshown), "\(unshown)")
        }

        let timeline = try await toolText(server, "get_timeline", span)
        let page = try #require(
            try JSONSerialization.jsonObject(with: Data(timeline.utf8)) as? [String: Any]
        )
        let screens = try #require(page["entries"] as? [[String: Any]]).filter {
            $0["kind"] as? String == "screen"
        }
        #expect(screens.count == 2)
        let labels = screens.map { entry in
            ["app", "windowTitle", "text"].map { entry[$0] as? String ?? "" }
        }
        #expect(Set(labels).count == 1)
        let silentWithout = [
            try await screenImage(server, ["at": fixture.at(0)]),
            try await screenImage(server, ["at": fixture.at(4)]),
        ]
        #expect(silentWithout.allSatisfy { $0.isUnavailable })
        try fixture.approve(fixture.frames[0])
        try fixture.approve(fixture.frames[2])
        let silentWith = [
            try await screenImage(server, ["at": fixture.at(0)]),
            try await screenImage(server, ["at": fixture.at(4)]),
        ]
        #expect(silentWith.allSatisfy { $0.images.count == 1 })
        #expect(silentWith.allSatisfy { $0.stills.first?["speech"] == nil })
        #expect(Set(silentWith.compactMap(\.images.first)).count == 2)

        try SampleFolder.write(
            "comparison.json",
            [
                "spoken": [
                    "transcriptBytes": transcript.utf8.count,
                    "replyBytesWithoutStill": spokenWithout.bytes,
                    "replyBytesWithStill": spokenWith.bytes,
                    "imagesWithoutStill": spokenWithout.images.count,
                    "imagesWithStill": spokenWith.images.count,
                ],
                "silent": [
                    "screenEntries": screens.count,
                    "distinctTextLabels": Set(labels).count,
                    "replyBytesWithoutStill": silentWithout.map(\.bytes),
                    "replyBytesWithStill": silentWith.map(\.bytes),
                    "distinctStills": Set(silentWith.compactMap(\.images.first)).count,
                ],
            ] as [String: Any]
        )
    }

    @Test func aLargeScreenBecomesASmallStillAndRefusalsReadNoMedia() async throws {
        let fixture = try await VisualFixture.make(frames: 2, width: 1_920, height: 1_200)
        defer { fixture.remove() }
        let server = try fixture.server()

        var refusedBytes = 0
        var refusedTimes: [Double] = []
        for _ in 0..<5 {
            refusedTimes.append(
                try await milliseconds {
                    let reply = try await screenImage(server, ["at": fixture.at(0)])
                    #expect(reply.isUnavailable)
                    refusedBytes = reply.bytes
                }
            )
        }
        #expect(refusedBytes < 600)
        #expect(fixture.opens.value == 0)

        let before = footprint()
        #expect(before > 0)
        var sharedTimes: [Double] = []
        var last: VisualReply?
        for _ in 0..<8 {
            try fixture.approve(fixture.frames[0])
            sharedTimes.append(
                try await milliseconds {
                    last = try await screenImage(server, ["at": fixture.at(0)])
                }
            )
        }
        let growth = footprint() - before
        let reply = try #require(last)
        let image = try #require(reply.images.first)
        let size = try #require(visualPixelSize(image))
        #expect(size.width == 768)
        #expect(size.height == 480)
        #expect(image.count <= VisualJPEG.byteLimit)
        #expect(reply.text.utf8.count <= 700)
        #expect(reply.bytes <= image.count * 4 / 3 + 1_200)
        #expect(!fixture.hasPlaintextMedia)

        for frame in fixture.frames {
            try fixture.approve(frame)
        }
        let pair = try await screenImage(server, ["since": fixture.at(0), "until": fixture.at(4)])
        #expect(pair.images.count == 2)
        #expect(pair.text.utf8.count <= 900)
        try SampleFolder.write(
            "cost.json",
            [
                "sourcePixels": [1_920, 1_200],
                "stillPixels": [size.width, size.height],
                "stillBytes": image.count,
                "noteBytes": reply.text.utf8.count,
                "replyBytesOneStill": reply.bytes,
                "replyBytesTwoStills": pair.bytes,
                "replyBytesRefused": refusedBytes,
                "sharedMilliseconds": sharedTimes.sorted(),
                "refusedMilliseconds": refusedTimes.sorted(),
                "footprintGrowthBytesAfter16Renders": growth,
                "mediaOpensWhileRefused": 0,
            ] as [String: Any]
        )
    }

    @Test func everyMillisecondIsReadAndWrittenBackUnchanged() throws {
        for second in ["2026-11-28T14:30:00", "2001-01-01T00:00:59", "2031-02-28T23:59:59"] {
            for millisecond in 0..<1_000 {
                let text = "\(second).\(String(millisecond + 1_000).dropFirst())Z"
                #expect(VisualTool.stamp(try #require(VisualTool.exactTime(text))) == text)
            }
            let whole = try #require(VisualTool.exactTime(second + "Z"))
            #expect(VisualTool.stamp(whole) == second + ".000Z")
            #expect(VisualTool.exactTime(second + ".5Z") == whole.addingTimeInterval(0.5))
        }
    }

    @Test func everySharedStillIsAMinimalJPEGWithNoMetadata() async throws {
        let fixture = try await VisualFixture.make(width: 960, height: 600)
        defer { fixture.remove() }
        let server = try fixture.server()
        var approved: [String] = []
        for frame in fixture.frames.prefix(3) {
            approved.append(try await fixture.preview(frame).get().sha256)
            try fixture.approve(frame)
        }
        let preview = try await fixture.preview(fixture.frames[0]).get()

        let reply = try await screenImage(
            server,
            ["since": fixture.at(0), "until": fixture.at(5)]
        )

        #expect(reply.images.count == 3)
        #expect(reply.images.map(visualDigest) == approved)
        #expect(reply.images.first == preview.image)
        let allowed: Set<UInt8> = [0xE0, 0xC0, 0xC4, 0xDB, 0xDD, 0xDA]
        for (image, still) in zip(reply.images, reply.stills) {
            let strict = try #require(StrictJPEG(image))
            #expect(strict.markers.first == 0xE0)
            #expect(strict.markers.filter { [0xC0, 0xC1, 0xC2].contains($0) }.count == 1)
            #expect(strict.markers.allSatisfy { allowed.contains($0) })
            #expect(strict.width == still["width"] as? Int)
            #expect(strict.height == still["height"] as? Int)
            #expect(max(strict.width, strict.height) == 768)
            #expect(image.count <= 196_608)
            #expect(VisualJPEG.minimal(image) == image)
            for text in ["Exif", "Photoshop", "ICC_PROFILE", "http://ns.adobe.com"] {
                #expect(image.range(of: Data(text.utf8)) == nil)
            }
        }

        let accepted = try #require(reply.images.first)
        let header = accepted.prefix(20)
        let rest = accepted.dropFirst(20)
        func segment(_ marker: UInt8, _ body: String) -> Data {
            Data([0xFF, marker, 0, UInt8(body.utf8.count + 2)]) + Data(body.utf8)
        }
        let exif = header + segment(0xE1, "Exif\u{0}\u{0}MM") + rest
        let comment = header + segment(0xFE, "made by a test") + rest
        let vendor = header + segment(0xED, "Photoshop 3.0") + rest
        for tagged in [exif, comment, vendor] {
            #expect(StrictJPEG(tagged) == nil)
            #expect(VisualJPEG.minimal(tagged) == accepted)
        }
        let broken = [
            accepted + Data([0]), accepted.dropLast(2), accepted.dropLast(1),
            Data(accepted.dropFirst(2)),
            header + segment(0xC0, "\u{8}\u{0}\u{1}\u{0}\u{1}\u{1}\u{1}\u{11}\u{0}") + rest,
            header + segment(0xC8, "other") + rest,
        ]
        let bare = Data([0xFF, 0xD8]) + rest
        #expect(StrictJPEG(bare) != nil)
        #expect(VisualJPEG.minimal(Data([0xFF, 0xD8]) + segment(0xE1, "Exif") + rest) == bare)
        for data in broken {
            #expect(StrictJPEG(Data(data)) == nil)
            #expect(VisualJPEG.minimal(Data(data)) == nil)
        }
    }

    @Test func threeStillsAtTheByteLimitFitOneMebibyte() {
        let images = RecallQueries.visualStillLimit * ((VisualJPEG.byteLimit + 2) / 3 * 4)
        #expect(images + 4_096 <= 1 << 20)
    }

    @Test func aScreenOverTheByteLimitStepsDownAndThenIsWithheld() throws {
        func picture(width: Int, height: Int, noisy: Bool) throws -> CGImage {
            let context = try #require(
                CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )
            )
            let pixels = try #require(context.data).bindMemory(
                to: UInt8.self,
                capacity: width * height * 4
            )
            var generator = SeededGenerator(seed: 0x5EED)
            for index in 0..<(width * height * 4) {
                pixels[index] =
                    noisy ? UInt8.random(in: 0...255, using: &generator) : UInt8(index / 4 % 97)
            }
            return try #require(context.makeImage())
        }

        let noise = try picture(width: 1_440, height: 900, noisy: true)
        let full = try #require(VisualJPEG.encode(noise, byteLimit: .max))
        #expect(full.width == 768)
        #expect(full.height == 480)
        let stepped = try #require(VisualJPEG.encode(noise, byteLimit: full.data.count - 1))
        #expect(stepped.width == 512)
        #expect(stepped.height == 320)
        #expect(stepped.data.count < full.data.count)
        #expect(VisualJPEG.encode(noise, byteLimit: stepped.data.count - 1) == nil)
        #expect(VisualJPEG.encode(noise, byteLimit: full.data.count) == full)

        let tall = try #require(
            VisualJPEG.encode(try picture(width: 300, height: 1_200, noisy: false))
        )
        #expect(tall.height == 768)
        #expect(tall.width == 192)
        let small = try #require(
            VisualJPEG.encode(try picture(width: 320, height: 192, noisy: false))
        )
        #expect(small.width == 320)
        #expect(small.height == 192)
    }

    @Test(.enabled(if: SampleFolder.url != nil))
    func writeAVisualSample() async throws {
        let fixture = try await VisualFixture.make(width: 960, height: 600)
        defer { fixture.remove() }
        try fixture.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: fixture.start.addingTimeInterval(1.5),
                endedAt: fixture.start.addingTimeInterval(2.5),
                speaker: "You",
                text: "move that one to the left"
            )
        )
        var cases: [[String: Any]] = []
        func record(
            _ name: String,
            _ server: any VisualEndpoint,
            method: String = "tools/call",
            _ arguments: [String: Any] = [:]
        ) async throws {
            let params: [String: Any] =
                method == "tools/call" ? ["name": VisualTool.name, "arguments": arguments] : [:]
            let request: [String: Any] = [
                "jsonrpc": "2.0", "id": cases.count + 1, "method": method, "params": params,
            ]
            let sent = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
            let reply = try #require(await server.handle(sent))
            cases.append([
                "name": name,
                "request": String(decoding: sent, as: UTF8.self),
                "response": String(decoding: reply, as: UTF8.self),
            ])
        }
        let shipped = MCPServer(queries: fixture.queries())
        let server = try fixture.server()
        let at = ["at": fixture.at(2)]
        let span = ["since": fixture.at(0), "until": fixture.at(7)]

        try await record("Shipped server: text tools only", shipped, method: "tools/list")
        try await record("Shipped server: the tool does not exist", shipped, at)
        try await record("Test server: image tools listed", server, method: "tools/list")
        try await record("Not approved: no pixels", server, at)
        try fixture.approve(fixture.frames[1])
        try await record("Approved moment: one still, no app or speech", server, at)
        try await record("Same approval again: no pixels", server, at)
        try fixture.approve(fixture.frames[1], as: .decline)
        try await record("Declined in the preview: no pixels", server, at)
        try fixture.configure(#"{"claudeHiddenBundleIDs":["example.sketch"]}"#)
        try fixture.approve(fixture.frames[1])
        try await record("App hidden from AI before approval: no pixels", server, at)
        try fixture.configure("{}")
        try fixture.approve(fixture.frames[1])
        try await record(
            "A newer frame exists before the asked time: no pixels",
            server,
            ["at": fixture.at(4.5)]
        )
        for frame in fixture.frames {
            try fixture.approve(frame)
        }
        try await record("Approved interval: three ordered stills", server, span)
        try await record("Same interval again: nothing approved, no pixels", server, span)
        try await record("Relative time: refused", server, ["at": "2h"])
        try await record(
            "Consent passed as an argument: refused",
            server,
            ["at": fixture.at(2), "approved": true]
        )

        try SampleFolder.write("cases.json", cases)
        try SampleFolder.write("cases.js", cases, prefix: "window.visualCases = ")
    }
}
