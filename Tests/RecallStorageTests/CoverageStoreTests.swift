import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private struct CoverageRig {
    let folder: URL
    let database: RecallDatabase
    let files: EncryptedFileStore
    let lazy: LazyMediaFiles
    let session = CaptureSessionID()
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        folder = try makeTemporaryFolder("coverage")
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        try HistoryStart.mark(database.fileURL, at: Date(timeIntervalSince1970: 1_600_000_000))
        let store = try EncryptedFileStore(
            dataDirectory: folder,
            key: DatabaseKey.random(),
            playbackFolder: folder.appendingPathComponent("playback")
        )
        files = store
        lazy = LazyMediaFiles { store }
    }

    var writer: CoverageWriter { CoverageWriter(database: database, files: lazy) }
    var reader: CoverageReader { CoverageReader(database: database, files: lazy) }
    var paths: CoverageFiles { CoverageFiles(dataDirectory: folder) }

    func reader(hiding filter: ShareFilter) -> CoverageReader {
        CoverageReader(database: database.hiding(filter), files: lazy)
    }

    func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    func fresh(
        _ second: TimeInterval,
        from start: TimeInterval,
        restriction: FrameRestriction = .shareable,
        apps: VisibleApps? = nil
    ) -> CoverageSlot {
        CoverageSlot(
            start: at(second),
            end: at(second + 0.5),
            state: .fresh(offsetMilliseconds: Int((second - start) * 1_000), source: .stream),
            restriction: restriction,
            affectedWindows: restriction.isLocalOnly ? [7] : [],
            apps: apps
        )
    }

    func shareable(
        from start: TimeInterval,
        frames seconds: [TimeInterval],
        slots: [CoverageSlot]? = nil,
        apps: VisibleApps? = nil,
        attested: Bool = true,
        attribution: AppAttribution = .captureFilter
    ) throws -> VideoSegment {
        let path = try files.write(
            Data("movie \(start)".utf8),
            kind: .video,
            startedAt: at(start),
            fileExtension: "mp4"
        )
        let saved = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: at(start),
                endedAt: at(start + 300),
                bytes: try EncryptedFileStore.size(of: files.folder.url(for: path)),
                width: 64,
                height: 36
            ),
            frames: seconds.map {
                PendingFrame(capturedAt: at($0), offsetMilliseconds: Int(($0 - start) * 1_000))
            }
        )
        if attested {
            let evidence = SegmentEvidence(
                session: session,
                slots: slots ?? seconds.map { fresh($0, from: start, apps: apps) },
                attribution: attribution
            )
            try writer.attest(saved, evidence: evidence)
        }
        return saved
    }

    func localOnly(
        from start: TimeInterval,
        frames seconds: [TimeInterval],
        apps: VisibleApps? = nil,
        movie: Data = Data("local pixels".utf8)
    ) throws -> LocalOnlyMovie {
        try writer.saveLocalOnly(
            movie: movie,
            displayID: 1,
            startedAt: at(start),
            endedAt: at(start + 300),
            width: 64,
            height: 36,
            evidence: SegmentEvidence(
                session: session,
                slots: seconds.map {
                    fresh($0, from: start, restriction: .localOnly(.addressUnknown), apps: apps)
                }
            )
        )
    }

    var olderBuild: VideoStore { VideoStore(database: database.database) }

    func rows() throws -> [VideoSegment] {
        try database.video.segments(from: .distantPast, to: .distantFuture)
    }

    func frames() throws -> [FrameRecord] {
        try database.video.frames(from: .distantPast, to: .distantFuture)
    }

    func mainFiles() -> [String] { MediaSweep.files(under: files.folder.root) }
    func coverageFiles() -> [String] { MediaSweep.files(under: paths.folder.root) }

    func ageCoverageFiles() throws {
        for path in coverageFiles() {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-3_600)],
                ofItemAtPath: paths.folder.root.appendingPathComponent(path).path
            )
        }
    }

    func sweep() throws -> MediaSweepReport {
        try MediaSweep(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: folder),
            playbackFolder: folder.appendingPathComponent("playback")
        ).run()
    }

    func pageURL(of witness: String) throws -> URL {
        try paths.folder.url(for: try #require(CoverageFiles.pagePath(forWitness: witness)))
    }
}

private struct ForcedFailure: Error {}

private func appList(_ count: Int, length: Int = 24, salt: Int = 0) -> VisibleApps {
    VisibleApps(
        bundleIDs: (0..<count).map { index in
            let name = String(format: "com.example.%03d.%05d.", index, salt)
            return name + String(repeating: "x", count: max(0, length - name.utf8.count))
        },
        browserWindows: 0
    )
}

@Suite struct CoverageStoreTests {
    @Test func aFullAppListProvesAFrameAndAnOverLimitListLeavesItUnproven() throws {
        let rig = try CoverageRig()
        try rig.database.moments.insert(
            makeMoment("visible", bundleID: "com.allowed", at: rig.at(0).timeIntervalSince1970)
        )
        let full = appList(CoverageLimits.maxVisibleApps)
        let over = appList(CoverageLimits.maxVisibleApps + 1)
        _ = try rig.shareable(
            from: 0,
            frames: [1, 2],
            slots: [rig.fresh(1, from: 0, apps: full), rig.fresh(2, from: 0, apps: over)]
        )
        let frames = try rig.frames()

        guard case .allowed(let proof) = try rig.reader.shareVerdict(for: frames[0]) else {
            Issue.record("a frame with a full app list must be allowed")
            return
        }
        #expect(proof.apps == full)
        #expect(try rig.reader.shareVerdict(for: frames[1]) == .refused(.unattributed))
        guard case .kept(let unproven) = try rig.reader.origin(of: frames[1]) else {
            Issue.record("the over-limit frame must still read as kept")
            return
        }
        #expect(unproven.apps == nil)
        for id in [full.bundleIDs[127], try #require(full.bundleIDs.last)] {
            let hidden = rig.reader(hiding: ShareFilter(bundleIDs: [id]))
            #expect(try hidden.shareVerdict(for: frames[0]) == .refused(.hidden))
        }
        let hidesOther = rig.reader(hiding: ShareFilter(bundleIDs: ["com.other"]))
        if case .refused = try hidesOther.shareVerdict(for: frames[0]) {
            Issue.record("an unrelated hide rule must not refuse")
        }
    }

    @Test func aPageWithoutTheCaptureFilterMarkIsNeverSharedButStaysUsable() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        let listed = try rig.shareable(
            from: 0,
            frames: [1],
            apps: apps,
            attribution: .windowListings
        )
        _ = try rig.shareable(from: 1_000, frames: [1_001], apps: apps)
        _ = try rig.localOnly(from: 2_000, frames: [2_001], apps: apps)
        let frames = try rig.frames()

        #expect(try rig.reader.shareVerdict(for: frames[0]) == .refused(.unattributed))
        guard case .kept(let kept) = try rig.reader.origin(of: frames[0]) else {
            Issue.record("the unmarked frame must still read as kept")
            return
        }
        #expect(kept.apps == apps)
        if case .refused = try rig.reader.shareVerdict(for: frames[1]) {
            Issue.record("the marked frame must be allowed")
        }
        let store = try CoverageStore(main: rig.files)
        guard case .page(let page) = store.page(forWitness: listed.file) else {
            Issue.record("the unmarked page must be readable")
            return
        }
        #expect(page.attribution == .windowListings)
        let encoded = try JSONEncoder().encode(page)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("attribution"))

        let local = try rig.reader.localOnlyFrames(from: rig.at(2_000), to: rig.at(2_300))
        #expect(local.map(\.apps) == [apps])
        _ = try rig.database.deleteRecords(from: rig.at(0), to: rig.at(3_000))
        #expect(try rig.rows().isEmpty)
        #expect(rig.coverageFiles().isEmpty)
        #expect(try rig.reader.shareVerdict(for: frames[1]) == .refused(.deleted))
    }

    @Test func aLocalOnlySegmentOverTheAppLimitStaysPlayableAndDeletable() throws {
        let rig = try CoverageRig()
        let over = try rig.localOnly(
            from: 0,
            frames: [1],
            apps: appList(CoverageLimits.maxVisibleApps + 1)
        )
        let full = appList(CoverageLimits.maxVisibleApps)
        _ = try rig.localOnly(from: 1_000, frames: [1_001], apps: full)

        let shown = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(2_000))
        #expect(shown.map(\.apps) == [nil, full])
        #expect(try rig.reader.movieStore().read(over.file) == Data("local pixels".utf8))
        #expect(try rig.reader.isLive(try #require(shown.first)))
        #expect(MediaLossLog(dataDirectory: rig.folder).entries().isEmpty)
        let hidesOther = rig.reader(hiding: ShareFilter(bundleIDs: ["com.other"]))
        let filtered = try hidesOther.localOnlyFrames(from: rig.at(0), to: rig.at(2_000))
        #expect(filtered.map(\.capturedAt) == [rig.at(1_001)])

        _ = try rig.database.deleteRecords(from: rig.at(0), to: rig.at(2_000))

        #expect(try rig.rows().isEmpty)
        #expect(rig.coverageFiles().isEmpty)
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(2_000)).isEmpty)
        #expect(try !rig.reader.isLive(try #require(shown.first)))
        #expect(throws: (any Error).self) { try rig.reader.movieStore().read(over.file) }
    }

    @Test func appListsThatDoNotFitAreLeftOutAndThePageStaysUnderItsLimit() throws {
        let rig = try CoverageRig()
        let store = try CoverageStore(main: rig.files)
        func page(_ slots: [CoverageSlot]) throws -> (witness: String, page: CoveragePage) {
            let witness = rig.files.folder.newRelativePath(
                kind: .video,
                date: rig.at(0),
                fileExtension: "mp4"
            )
            let page = CoveragePage(
                path: try #require(CoverageFiles.pagePath(forWitness: witness)),
                displayID: 1,
                session: rig.session,
                start: rig.at(0),
                end: rig.at(300),
                movie: CoverageMovie(
                    file: witness,
                    bytes: 10,
                    width: 64,
                    height: 36,
                    sha256: String(repeating: "a", count: 64)
                ),
                slots: slots
            )
            return (witness, page)
        }
        func stored(_ witness: String) throws -> CoveragePage {
            guard case .page(let page) = store.page(forWitness: witness) else {
                throw CoverageProblem.overLimit
            }
            return page
        }
        func size(_ witness: String) throws -> Int {
            try EncryptedFileStore.size(of: rig.pageURL(of: witness))
        }

        let changing = try page(
            (0..<300).map {
                rig.fresh(
                    Double($0),
                    from: 0,
                    apps: appList(CoverageLimits.maxVisibleApps, salt: $0)
                )
            }
        )
        try store.write(changing.page)
        let partly = try stored(changing.witness)
        let each = CoverageLimits.maxVisibleApps * (24 + 3)
        let fits = CoverageLimits.maxWitnessBytes / each
        #expect(fits < 300)
        #expect(partly.slots.count == 300)
        #expect(partly.slots.prefix(fits).allSatisfy { $0.apps != nil })
        #expect(partly.slots.dropFirst(fits).allSatisfy { $0.apps == nil })
        #expect(try size(changing.witness) <= CoverageLimits.maxPageBytes)

        let long = (0..<15).map { appList(128, length: 255, salt: $0) }
        let crowded = try page(
            (0..<3_600).map { index in
                CoverageSlot(
                    start: rig.at(Double(index) * 0.08),
                    end: rig.at(Double(index) * 0.08 + 0.05),
                    state: .fresh(offsetMilliseconds: index * 80, source: .stream),
                    apps: long[index % 15]
                )
            }
        )
        #expect(crowded.page.fittingWitnesses() == crowded.page)
        let plain = try JSONEncoder().encode(crowded.page)
        #expect(plain.count > CoverageLimits.maxPageBytes)
        try store.write(crowded.page)
        let bare = try stored(crowded.witness)
        #expect(bare.slots.map(\.state) == crowded.page.slots.map(\.state))
        #expect(!bare.hasWitness)
        #expect(try size(crowded.witness) <= CoverageLimits.maxPageBytes)
    }

    @Test func aRolledBackDeleteKeepsRowsAndBytesThenARealDeleteRemovesThem() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        let shared = try rig.shareable(from: 0, frames: [1], apps: apps)
        let local = try rig.localOnly(from: 1_000, frames: [1_001])
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(2_000), end: rig.at(2_100), state: .blocked(.away))],
            displayID: 1,
            session: rig.session
        )
        let frame = try #require(try rig.frames().first)
        let filesBefore = rig.coverageFiles().sorted()
        let everything = (from: Date(timeIntervalSince1970: 0), to: Date.distantFuture)
        let pending = try rig.files.write(
            Data("pending".utf8),
            kind: .audio,
            startedAt: Date(),
            fileExtension: "m4a"
        )
        try PendingMediaRows.keep(
            .audio(
                AudioSegment(
                    stream: .mic,
                    file: pending,
                    startedAt: Date(),
                    endedAt: Date(),
                    bytes: try EncryptedFileStore.size(of: rig.files.folder.url(for: pending))
                )
            ),
            in: rig.files
        )

        #expect(throws: POSIXError.self) {
            try rig.database.deleteRecords(
                from: everything.from,
                to: everything.to,
                discardPendingIn: rig.files.folder,
                removePending: { _ in throw POSIXError(.EIO) }
            )
        }
        let video = rig.database.video
        let deletes: [() throws -> Void] = [
            { try video.deleteSegments(from: everything.from, to: everything.to) },
            { try video.deleteSegments(endedBefore: everything.to) },
            { for row in try rig.rows() { try video.deleteSegment(id: try #require(row.id)) } },
        ]
        for delete in deletes {
            #expect(throws: ForcedFailure.self) {
                try rig.database.inTransaction {
                    try delete()
                    #expect(try rig.rows().isEmpty)
                    throw ForcedFailure()
                }
            }
        }

        #expect(try rig.rows().count == 3)
        #expect(rig.coverageFiles().sorted() == filesBefore)
        #expect(try rig.files.read(shared.file) == Data("movie 0.0".utf8))
        #expect(try rig.reader.movieStore().read(local.file) == Data("local pixels".utf8))
        guard case .allowed = try rig.reader.shareVerdict(for: frame) else {
            Issue.record("the attested frame must still be provable after a rollback")
            return
        }
        let shown = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(3_000))
        #expect(shown.map(\.movie) == [local])
        #expect(try rig.reader.isLive(try #require(shown.first)))
        let before = try rig.reader.coverage(from: rig.at(2_000), to: rig.at(2_100), displayID: 1)
        #expect(before.map(\.answer) == [.blocked(.away)])

        let deleted = try rig.database.deleteRecords(
            from: everything.from,
            to: everything.to,
            discardPendingIn: rig.files.folder
        )

        #expect(deleted.videoSegments.count == 3)
        #expect(try rig.rows().isEmpty)
        #expect(rig.coverageFiles().isEmpty)
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(3_000)).isEmpty)
        #expect(try !rig.reader.isLive(try #require(shown.first)))
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.deleted))
        #expect(throws: (any Error).self) { try rig.reader.movieStore().read(local.file) }
        let after = try rig.reader.coverage(from: rig.at(0), to: rig.at(3_000), displayID: 1)
        #expect(after.map(\.answer) == [.unknown(.noRecord)])
    }

    @Test func aRolledBackOuterTransactionKeepsFilesQueuedByAFinishedInnerScope() throws {
        let rig = try CoverageRig()
        let kept = try rig.localOnly(from: 0, frames: [1])

        #expect(throws: ForcedFailure.self) {
            try rig.database.inTransaction {
                try rig.database.database.inWriteScope {
                    _ = try rig.database.video.deleteSegments(from: rig.at(0), to: rig.at(10))
                }
                throw ForcedFailure()
            }
        }
        try rig.database.inTransaction {}
        _ = try rig.database.database.inWriteScope { try rig.rows() }

        #expect(rig.coverageFiles().count == 2)
        let left = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(300))
        #expect(left.map(\.movie) == [kept])
        #expect(try rig.reader.movieStore().read(kept.file) == Data("local pixels".utf8))
    }

    @Test func shareVerdictRefusesWhenAnotherPageCoversTheSameInstant() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        _ = try rig.shareable(from: 0, frames: [1, 50, 100, 200], apps: apps)
        let frames = try rig.frames()
        for frame in frames {
            guard case .allowed = try rig.reader.shareVerdict(for: frame) else {
                Issue.record("expected an allowed verdict before the overlap")
                return
            }
        }

        try rig.writer.record(
            gaps: [
                CoverageSlot(start: rig.at(0.5), end: rig.at(2), state: .blocked(.privateWindow))
            ],
            displayID: 1,
            session: rig.session
        )
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(49), end: rig.at(51), state: .missing(.other))],
            displayID: 1,
            session: rig.session
        )
        let other = CoverageSlot(
            start: rig.at(99.75),
            end: rig.at(100.25),
            state: .fresh(offsetMilliseconds: 750, source: .stream),
            apps: apps
        )
        _ = try rig.shareable(from: 99, frames: [99.75], slots: [other])
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(199), end: rig.at(201), state: .blocked(.away))],
            displayID: 1,
            session: rig.session
        )
        let unreadable = try #require(try rig.rows().last?.file)
        try Data("not a page".utf8).write(to: try rig.pageURL(of: unreadable))
        for frame in frames {
            #expect(try rig.reader.shareVerdict(for: frame) == .refused(.mismatch))
        }
    }

    @Test func shareVerdictAllowsFramesCapturedAtFractionalTimes() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        let start = 5_000.3337
        let seconds = (0..<24).map { start + Double($0) * 7.0123457 }
        _ = try rig.shareable(from: start, frames: seconds, apps: apps)
        _ = try rig.localOnly(from: 6_000.4242, frames: [6_000.4242, 6_001.7171])
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(5_000), end: rig.at(5_300), state: .blocked(.away))],
            displayID: 2,
            session: rig.session
        )

        let frames = try rig.frames()
        #expect(frames.count == seconds.count)
        var drifted = 0
        for (frame, second) in zip(frames, seconds) {
            if frame.capturedAt != rig.at(second) { drifted += 1 }
            guard case .allowed(let proof) = try rig.reader.shareVerdict(for: frame) else {
                Issue.record("a frame at second \(second) must be allowed")
                continue
            }
            #expect(proof.capturedAt == rig.at(second))
        }
        #expect(drifted > 0)
        let local = try rig.reader.localOnlyFrames(from: rig.at(6_000), to: rig.at(6_300))
        #expect(local.map(\.capturedAt) == [rig.at(6_000.4242), rig.at(6_001.7171)])
        for frame in local {
            #expect(try rig.reader.isLive(frame))
        }
    }

    @Test func shareVerdictUsesTheExactInstantAtFractionalOverlapEdges() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        let start = 7_000.6181
        let seconds = [10.1234567, 20.7654321, 30.3141592, 40.2718281, 50.5772156].map {
            start + $0
        }
        _ = try rig.shareable(from: start, frames: seconds, apps: apps)
        let frames = try rig.frames()
        func allowed(_ index: Int) throws -> Bool {
            if case .allowed = try rig.reader.shareVerdict(for: frames[index]) { return true }
            return false
        }
        func block(from first: TimeInterval, to last: TimeInterval) throws {
            try rig.writer.record(
                gaps: [
                    CoverageSlot(start: rig.at(first), end: rig.at(last), state: .blocked(.away))
                ],
                displayID: 1,
                session: rig.session
            )
        }
        for index in frames.indices {
            #expect(try allowed(index))
        }

        try block(from: seconds[0] - 1.25, to: seconds[0])
        try block(from: seconds[1], to: seconds[1] + 0.3)
        try block(from: seconds[2] - 1, to: seconds[2] + 0.0001)
        try block(from: seconds[3] + 0.0001, to: seconds[3] + 0.3)

        #expect(0.0001 < CoverageLimits.timeTolerance)
        #expect(try allowed(0))
        #expect(try rig.reader.shareVerdict(for: frames[1]) == .refused(.mismatch))
        #expect(try rig.reader.shareVerdict(for: frames[2]) == .refused(.mismatch))
        #expect(try allowed(3))
        #expect(try allowed(4))
    }

    @Test func aRolledBackInnerScopeKeepsItsFilesWhileTheOuterDeleteCommits() throws {
        let rig = try CoverageRig()
        let kept = try rig.localOnly(from: 0, frames: [1])
        _ = try rig.localOnly(from: 1_000, frames: [1_001])

        try rig.database.inTransaction {
            #expect(throws: ForcedFailure.self) {
                try rig.database.database.inWriteScope {
                    try rig.database.video.deleteSegments(from: rig.at(0), to: rig.at(10))
                    throw ForcedFailure()
                }
            }
            try rig.database.video.deleteSegments(from: rig.at(1_000), to: rig.at(1_010))
            #expect(rig.coverageFiles().count == 4)
        }

        #expect(rig.coverageFiles().count == 2)
        let left = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(2_000))
        #expect(left.map(\.movie) == [kept])
        #expect(try rig.reader.movieStore().read(kept.file) == Data("local pixels".utf8))
    }

    @Test func localOnlySegmentIsUnreachableThroughFrameRowsAndMediaFolder() throws {
        let rig = try CoverageRig()
        let movie = try rig.localOnly(from: 0, frames: [1, 2])

        #expect(try rig.frames().isEmpty)
        #expect(try rig.database.video.frameCount() == 0)
        #expect(try rig.database.video.frame(nearest: rig.at(1)) == nil)
        #expect(rig.mainFiles().isEmpty)
        #expect(!MediaFolder(dataDirectory: rig.folder).hasFiles())
        #expect(PendingMediaRows.count(in: rig.files.folder) == 0)
        let row = try #require(try rig.rows().first)
        #expect(try rig.rows().count == 1)
        #expect(row.file != movie.file)
        #expect(CoverageFiles.localPath(forWitness: row.file) == movie.file)
        #expect(row.bytes == movie.bytes)
        for file in [row.file, movie.file] {
            #expect(
                !FileManager.default.fileExists(atPath: try rig.files.folder.url(for: file).path)
            )
            #expect(throws: (any Error).self) { try rig.files.read(file) }
        }

        let local = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(300))
        #expect(local.map(\.offsetMilliseconds) == [1_000, 2_000])
        #expect(local.allSatisfy { $0.restriction == .localOnly(.addressUnknown) })
        #expect(try rig.reader.movieStore().read(movie.file) == Data("local pixels".utf8))
        let sealed = try rig.reader.movieStore().folder.url(for: movie.file)
        #expect(try CoverageStore.digest(of: sealed).sha256 == movie.sealedSHA256)
        #expect(try rig.reader.isLive(try #require(local.first)))
    }

    @Test func rangeDeleteRemovesLocalOnlyRowsAndFiles() throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0, frames: [1])
        _ = try rig.localOnly(from: 1_000, frames: [1_001])

        _ = try rig.database.deleteRecords(from: rig.at(0), to: rig.at(10))

        let left = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(2_000))
        #expect(left.map(\.capturedAt) == [rig.at(1_001)])
        #expect(rig.coverageFiles().count == 2)
    }

    @Test func deletesByAnOlderBuildCannotResurfaceBeforeAnySweep() throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0, frames: [1])
        _ = try rig.localOnly(from: 1_000, frames: [1_001])
        _ = try rig.localOnly(from: 2_000, frames: [2_001])
        let before = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(3_000))
        #expect(before.count == 3)
        let last = try #require(try rig.rows().last?.id)

        try rig.olderBuild.deleteSegments(from: rig.at(0), to: rig.at(10))
        try rig.olderBuild.deleteSegments(endedBefore: rig.at(1_500))
        try rig.olderBuild.deleteSegment(id: last)

        #expect(rig.coverageFiles().count == 6)
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(3_000)).isEmpty)
        for frame in before {
            #expect(try !rig.reader.isLive(frame))
        }
        let spans = try rig.reader.coverage(from: rig.at(0), to: rig.at(3_000), displayID: 1)
        #expect(spans.map(\.answer) == [.unknown(.noRecord)])

        try rig.ageCoverageFiles()
        #expect(try rig.sweep().removed == 6)
        #expect(rig.coverageFiles().isEmpty)
    }

    @Test func everyDeletePathOfThisBuildRemovesCoverageFilesAtOnce() throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0, frames: [1])
        let attested = try rig.shareable(from: 1_000, frames: [1_001])
        _ = try rig.localOnly(from: 2_000, frames: [2_001])
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(3_000), end: rig.at(3_100), state: .blocked(.away))],
            displayID: 1,
            session: rig.session
        )
        _ = try rig.localOnly(from: 4_000, frames: [4_001])
        #expect(rig.coverageFiles().count == 8)

        _ = try rig.database.deleteRecords(from: rig.at(0), to: rig.at(10))
        #expect(rig.coverageFiles().count == 6)
        try rig.database.video.deleteSegment(id: try #require(attested.id))
        #expect(rig.coverageFiles().count == 5)
        try rig.database.video.deleteSegments(endedBefore: rig.at(2_500))
        #expect(rig.coverageFiles().count == 3)
        _ = try VideoRetention(
            database: rig.database,
            mediaFolder: MediaFolder(dataDirectory: rig.folder)
        ).purgeVideo(olderThan: rig.at(3_500))
        #expect(rig.coverageFiles().count == 2)
        _ = try rig.database.hiding(ShareFilter(bundleIDs: ["com.other"])).video
            .deleteSegments(from: rig.at(4_000), to: rig.at(4_010))
        #expect(rig.coverageFiles().isEmpty)
        #expect(try rig.rows().isEmpty)
    }

    @Test func sweepKeepsWitnessedFilesAndFreshOrphans() throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0, frames: [1])
        _ = try rig.shareable(from: 1_000, frames: [1_001])
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(400), end: rig.at(500), state: .blocked(.away))],
            displayID: 1,
            session: rig.session
        )
        try rig.ageCoverageFiles()
        #expect(try rig.sweep().removed == 0)
        #expect(rig.coverageFiles().count == 4)

        try rig.olderBuild.deleteSegments(from: rig.at(0), to: rig.at(2_000))
        let orphan = rig.paths.folder.root.appendingPathComponent("page/2026-01-01/stray.bin")
        try FileManager.default.createDirectory(
            at: orphan.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: orphan)
        #expect(try rig.sweep().removed == 4)
        #expect(rig.coverageFiles() == ["page/2026-01-01/stray.bin"])
    }

    @Test func retentionByAgeAndExpiryRemoveOnlyCoverageWitnesses() throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0, frames: [1])
        let kept = try rig.shareable(from: 400, frames: [401])
        try rig.writer.record(
            gaps: [
                CoverageSlot(start: rig.at(800), end: rig.at(900), state: .missing(.sourceStopped))
            ],
            displayID: 1,
            session: rig.session
        )
        let retention = CoverageRetention(database: rig.database, folder: rig.files.folder)
        #expect(CoverageRetention.bytes(in: rig.files.folder) > 0)
        #expect(try retention.localOnly(endedBefore: rig.at(5_000)).count == 2)
        #expect(try retention.localOnly(endedBefore: rig.at(100)).isEmpty)

        let expiry = try retention.expire(endedBefore: rig.at(5_000))

        #expect(expiry.removed == 2)
        #expect(expiry.errors.isEmpty)
        let rows = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
        #expect(rows.map(\.id) == [kept.id])
        #expect(rig.coverageFiles().count == 1)
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(300)).isEmpty)
    }

    @Test func shareVerdictNeedsAPageAWitnessAndTheSameMovieBytes() throws {
        let rig = try CoverageRig()
        let apps = VisibleApps(bundleIDs: ["com.allowed"], browserWindows: 0)
        _ = try rig.shareable(from: 0, frames: [1], attested: false)
        _ = try rig.shareable(from: 1_000, frames: [1_001])
        let proven = try rig.shareable(from: 2_000, frames: [2_001], apps: apps)
        let tampered = try rig.shareable(from: 3_000, frames: [3_001], apps: apps)
        let frames = try rig.frames()

        #expect(try rig.reader.shareVerdict(for: frames[0]) == .refused(.unknownProvenance))
        #expect(try rig.reader.origin(of: frames[0]) == .unknown(.noRecord))
        #expect(try rig.reader.shareVerdict(for: frames[1]) == .refused(.unattributed))
        guard case .allowed(let proof) = try rig.reader.shareVerdict(for: frames[2]) else {
            Issue.record("expected an allowed verdict")
            return
        }
        #expect(proof.apps == apps)
        #expect(proof.capturedAt == rig.at(2_001))
        let movie = try rig.files.folder.url(for: proven.file)
        #expect(try CoverageStore.digest(of: movie).sha256 == proof.sealedSHA256)

        let other = try rig.files.folder.url(for: tampered.file)
        var bytes = try Data(contentsOf: other)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: other)
        #expect(try rig.reader.shareVerdict(for: frames[3]) == .refused(.mismatch))

        var moved = frames[2]
        moved.offsetMilliseconds += 1
        #expect(try rig.reader.shareVerdict(for: moved) == .refused(.deleted))
        let shifted = CoverageSlot(
            start: rig.at(4_002),
            end: rig.at(4_002.5),
            state: .fresh(offsetMilliseconds: 2_500, source: .stream),
            apps: apps
        )
        _ = try rig.shareable(
            from: 4_000,
            frames: [4_001, 4_002],
            slots: [rig.fresh(4_001, from: 4_000, apps: apps), shifted]
        )
        let later = try rig.frames()
        if case .refused = try rig.reader.shareVerdict(for: later[4]) {
            Issue.record("the attested frame of the mixed page must be allowed")
        }
        #expect(try rig.reader.shareVerdict(for: later[5]) == .refused(.mismatch))
        try rig.database.video.deleteFrames(from: rig.at(2_000), to: rig.at(2_300))
        #expect(try rig.reader.shareVerdict(for: frames[2]) == .refused(.deleted))
    }

    @Test func corruptSwappedOrMismatchedPagesReadAsUnknown() throws {
        let rig = try CoverageRig()
        let first = try rig.localOnly(from: 0, frames: [1])
        let second = try rig.localOnly(from: 1_000, frames: [1_001])
        let third = try rig.localOnly(from: 2_000, frames: [2_001])
        let shared = try rig.shareable(
            from: 3_000,
            frames: [3_001],
            apps: VisibleApps(bundleIDs: ["com.example"], browserWindows: 0)
        )
        let witnesses = try rig.rows().map(\.file)

        let page = try rig.pageURL(of: witnesses[0])
        var bytes = try Data(contentsOf: page)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: page)
        try FileManager.default.removeItem(at: try rig.pageURL(of: witnesses[1]))
        try FileManager.default.copyItem(
            at: try rig.pageURL(of: witnesses[2]),
            to: try rig.pageURL(of: witnesses[1])
        )
        try FileManager.default.removeItem(at: try rig.pageURL(of: shared.file))
        try FileManager.default.copyItem(
            at: try rig.pageURL(of: witnesses[2]),
            to: try rig.pageURL(of: shared.file)
        )

        let local = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(4_000))
        #expect(local.map(\.capturedAt) == [rig.at(2_001)])
        let spans = try rig.reader.coverage(from: rig.at(0), to: rig.at(1_300), displayID: 1)
        #expect(spans.map(\.answer).contains(.unknown(.unreadable)))
        let frame = try #require(try rig.frames().first)
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unreadable))

        #expect(first.file != second.file)
        let merged = try rig.files.folder.url(for: third.file)
        try FileManager.default.createDirectory(
            at: merged.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(
            at: try rig.reader.movieStore().folder.url(for: third.file),
            to: merged
        )
        let named = try rig.files.folder.url(for: witnesses[2])
        #expect(!FileManager.default.fileExists(atPath: named.path))
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(4_000)).count == 1)

        try FileManager.default.createDirectory(
            at: named.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("copy".utf8).write(to: named)
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(4_000)).isEmpty)
    }

    @Test func aLocalOnlyMovieKeepsTheExactTimesOfItsPage() throws {
        let rig = try CoverageRig()
        let saved = try rig.localOnly(from: 0.4, frames: [0.4, 1.4])
        let row = try #require(try rig.rows().first)
        #expect(row.startedAt > saved.startedAt)
        #expect(row.endedAt > saved.endedAt)

        let frames = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(400))
        #expect(frames.map(\.capturedAt) == [rig.at(0.4), rig.at(1.4)])
        #expect(frames.allSatisfy { $0.movie == saved })
    }

    @Test(arguments: ["started_at", "ended_at"])
    func aLocalOnlyPageFromAnotherTimeIsNotUsed(_ column: String) throws {
        let rig = try CoverageRig()
        _ = try rig.localOnly(from: 0.4, frames: [0.4])
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(400)).count == 1)

        try rig.database.database.execute(
            "UPDATE video_segments SET \(column) = \(column) + 0.0006"
        )
        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(400)).isEmpty)
    }

    @Test func swappedLocalOnlyMoviesNoLongerMatchTheirDigest() throws {
        let rig = try CoverageRig()
        let one = try rig.localOnly(from: 0, frames: [1], movie: Data("pixels A".utf8))
        let two = try rig.localOnly(from: 1_000, frames: [1_001], movie: Data("pixels B".utf8))
        let store = try rig.reader.movieStore()
        let first = try store.folder.url(for: one.file)
        let second = try store.folder.url(for: two.file)
        let spare = first.appendingPathExtension("spare")

        try FileManager.default.moveItem(at: first, to: spare)
        try FileManager.default.moveItem(at: second, to: first)
        try FileManager.default.moveItem(at: spare, to: second)

        let frames = try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(2_000))
        #expect(frames.count == 2)
        for frame in frames {
            let url = try store.folder.url(for: frame.movie.file)
            #expect(try CoverageStore.digest(of: url).sha256 != frame.movie.sealedSHA256)
        }
    }

    @Test func coverageSeparatesKeptUnchangedMissingBlockedAndUnknown() throws {
        let rig = try CoverageRig()
        let slots = [
            rig.fresh(1, from: 0),
            CoverageSlot(start: rig.at(2), end: rig.at(3), state: .unchanged(since: rig.at(1))),
            CoverageSlot(start: rig.at(3), end: rig.at(4), state: .missing(.savingBehind)),
            CoverageSlot(start: rig.at(4), end: rig.at(6), state: .blocked(.privateWindow)),
        ]
        _ = try rig.shareable(from: 0, frames: [1], slots: slots)
        try rig.writer.record(
            gaps: [CoverageSlot(start: rig.at(400), end: rig.at(450), state: .blocked(.away))],
            displayID: 1,
            session: rig.session
        )

        let spans = try rig.reader.coverage(from: rig.at(0), to: rig.at(500), displayID: 1)

        #expect(spans.first?.start == rig.at(0))
        #expect(spans.last?.end == rig.at(500))
        #expect(zip(spans, spans.dropFirst()).allSatisfy { $0.end == $1.start })
        let answers = spans.map(\.answer)
        guard case .kept(let fresh) = answers[1], case .kept(let again) = answers[3] else {
            Issue.record("expected kept answers, got \(answers)")
            return
        }
        #expect(answers[0] == .unknown(.noRecord))
        #expect(fresh.isFresh && fresh.capturedAt == rig.at(1) && fresh.session == rig.session)
        #expect(answers[2] == .unknown(.noRecord))
        #expect(!again.isFresh && again.capturedAt == rig.at(1))
        #expect(answers[4] == .missing(.savingBehind))
        #expect(answers[5] == .blocked(.privateWindow))
        #expect(answers[6] == .unknown(.noRecord))
        #expect(answers[7] == .blocked(.away))
        #expect(answers[8] == .unknown(.noRecord))
        #expect(
            try rig.reader.coverage(from: rig.at(0), to: rig.at(500), displayID: 2).map(\.answer)
                == [.unknown(.noRecord)]
        )

        try rig.database.video.deleteFrames(from: rig.at(0), to: rig.at(2))
        let after = try rig.reader.coverage(from: rig.at(1), to: rig.at(3), displayID: 1)
        #expect(!after.contains { if case .kept = $0.answer { true } else { false } })
    }

    @Test func hideRulesApplyToTheWitnessAtReadTime() throws {
        let rig = try CoverageRig()
        try rig.database.moments.insert(
            makeMoment("visible", bundleID: "com.allowed", at: rig.at(0).timeIntervalSince1970)
        )
        let both = VisibleApps(bundleIDs: ["com.allowed", "com.hidden"], browserWindows: 1)
        _ = try rig.shareable(from: 0, frames: [1], apps: both)
        _ = try rig.localOnly(from: 1_000, frames: [1_001], apps: both)
        _ = try rig.localOnly(from: 2_000, frames: [2_001])
        let frame = try #require(try rig.frames().first)
        let hidesApp = rig.reader(hiding: ShareFilter(bundleIDs: ["com.hidden"]))
        let hidesSite = rig.reader(hiding: ShareFilter(hosts: ["example.com"]))
        let hidesOther = rig.reader(hiding: ShareFilter(bundleIDs: ["com.other"]))

        #expect(try rig.reader.localOnlyFrames(from: rig.at(0), to: rig.at(3_000)).count == 2)
        #expect(try hidesApp.shareVerdict(for: frame) == .refused(.hidden))
        #expect(try hidesSite.shareVerdict(for: frame) == .refused(.hidden))
        #expect(try hidesApp.localOnlyFrames(from: rig.at(0), to: rig.at(3_000)).isEmpty)
        #expect(try hidesSite.localOnlyFrames(from: rig.at(0), to: rig.at(3_000)).isEmpty)
        let shown = try hidesOther.localOnlyFrames(from: rig.at(0), to: rig.at(3_000))
        #expect(shown.map(\.capturedAt) == [rig.at(1_001)])
        if case .refused = try hidesOther.shareVerdict(for: frame) {
            Issue.record("an unrelated hide rule must not refuse")
        }
    }

    @Test func anUnprovenListHidesButNeverProvesAlsoWhileThePictureStands() throws {
        let rig = try CoverageRig()
        try rig.database.moments.insert(
            makeMoment("visible", bundleID: "com.allowed", at: rig.at(0).timeIntervalSince1970)
        )
        let both = VisibleApps(bundleIDs: ["com.allowed", "com.hidden"], browserWindows: 0)
        var fresh = rig.fresh(1, from: 0)
        fresh.apps = nil
        fresh.seenApps = both
        let slots = [
            fresh,
            CoverageSlot(start: rig.at(2), end: rig.at(3), state: .unchanged(since: rig.at(1))),
        ]
        _ = try rig.shareable(from: 0, frames: [1], slots: slots)
        let frame = try #require(try rig.frames().first)
        let id = try #require(frame.id)
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unattributed))
        #expect(try rig.reader.lists(of: [frame]) == FrameLists(apps: [id: both]))

        func kept(_ reader: CoverageReader) throws -> [KeptEvidence] {
            try reader.coverage(from: rig.at(1), to: rig.at(3), displayID: 1).compactMap {
                if case .kept(let evidence) = $0.answer { evidence } else { nil }
            }
        }
        let shown = try kept(rig.reader)
        #expect(shown.map(\.isFresh) == [true, false])
        #expect(shown.allSatisfy { $0.apps == nil && $0.seenApps == both })
        let hiding = rig.reader(hiding: ShareFilter(bundleIDs: ["com.hidden"]))
        #expect(try kept(hiding).isEmpty)
        #expect(try hiding.shareVerdict(for: frame) == .refused(.hidden))
    }

    @Test func invalidEvidenceWritesNothing() throws {
        let rig = try CoverageRig()
        let frames = [PendingFrame(capturedAt: rig.at(1), offsetMilliseconds: 1_000)]
        let wrongOffset = SegmentEvidence(session: rig.session, slots: [rig.fresh(2, from: 0)])
        let extra = SegmentEvidence(
            session: rig.session,
            slots: [rig.fresh(1, from: 0), rig.fresh(2, from: 0)]
        )
        #expect(throws: CoverageProblem.evidenceMismatch) {
            try CoverageWriter.isLocalOnly(wrongOffset, frames: frames)
        }
        #expect(throws: CoverageProblem.evidenceMismatch) {
            try CoverageWriter.isLocalOnly(extra, frames: frames)
        }
        #expect(throws: CoverageProblem.evidenceMismatch) {
            try rig.writer.saveLocalOnly(
                movie: Data("x".utf8),
                displayID: 1,
                startedAt: rig.at(0),
                endedAt: rig.at(300),
                width: 64,
                height: 36,
                evidence: SegmentEvidence(session: rig.session, slots: [rig.fresh(1, from: 0)])
            )
        }
        #expect(throws: (any Error).self) {
            try rig.writer.record(gaps: [rig.fresh(1, from: 0)], displayID: 1, session: rig.session)
        }
        #expect(rig.coverageFiles().isEmpty)
        #expect(try rig.database.video.segments(from: .distantPast, to: .distantFuture).isEmpty)
    }
}
