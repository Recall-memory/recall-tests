import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private struct EvidenceRig {
    let folder: URL
    let database: RecallDatabase
    let mediaFiles: LazyMediaFiles
    let session = CaptureSessionID()
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    init() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let key = DatabaseKey.random()
        mediaFiles = LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    var saver: SegmentSaver { SegmentSaver(database: database, mediaFiles: mediaFiles) }
    var reader: CoverageReader { CoverageReader(database: database, files: mediaFiles) }

    var frames: [KeptFrame] {
        [10, 11].map {
            KeptFrame(
                capturedAt: start.addingTimeInterval($0),
                offsetMilliseconds: Int($0 * 1_000)
            )
        }
    }

    var segment: ClosedSegment {
        ClosedSegment(
            displayID: 1,
            startedAt: start,
            endedAt: start.addingTimeInterval(300),
            width: 64,
            height: 36,
            movie: Data(repeating: 7, count: 64),
            frames: frames
        )
    }

    func evidence(_ restriction: FrameRestriction, apps: VisibleApps? = nil) -> SegmentEvidence {
        .kept(
            session: session,
            frames: frames.enumerated().map { index, frame in
                SegmentEvidence.Kept(
                    frame: frame,
                    source: index == 0 ? .stream : .snapshot,
                    restriction: index == 0 ? .shareable : restriction,
                    affectedWindows: index == 0 || !restriction.isLocalOnly ? [] : [12, 4],
                    apps: apps
                )
            }
        )
    }

    func fileCount(under name: String) -> Int {
        let root = folder.appendingPathComponent(name)
        let walker = FileManager.default.enumerator(atPath: root.path)
        var count = 0
        while walker?.nextObject() != nil {
            if walker?.fileAttributes?[.type] as? FileAttributeType == .typeRegular { count += 1 }
        }
        return count
    }
}

@Suite struct SegmentEvidenceTests {
    @Test func shareableEvidenceKeepsTheLegacyRowsAndAddsAPage() throws {
        let rig = try EvidenceRig()
        let apps = VisibleApps(bundleIDs: ["com.example.editor"], browserWindows: 0)

        var evidence = rig.evidence(.shareable, apps: apps)
        evidence.attribution = .captureFilter
        let saved = try rig.saver.save(rig.segment, evidence: evidence)

        guard case .shareable(let segment, attested: true) = saved else {
            Issue.record("expected an attested shareable segment, got \(saved)")
            return
        }
        let rows = try rig.database.video.frames(from: .distantPast, to: .distantFuture)
        #expect(rows.map(\.offsetMilliseconds) == [10_000, 11_000])
        #expect(rows.allSatisfy { $0.videoSegmentID == segment.id })
        #expect(rig.fileCount(under: MediaFolder.folderName) == 1)
        guard case .allowed(let proof) = try rig.reader.shareVerdict(for: rows[1]) else {
            Issue.record("expected an allowed verdict")
            return
        }
        #expect(proof.apps == apps)
        #expect(try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture).isEmpty)
        #expect(MediaLossLog(dataDirectory: rig.folder).entries().isEmpty)
    }

    @Test func theLogLineAboutASavedListHasOnlyCounts() throws {
        let rig = try EvidenceRig()
        let apps = VisibleApps(bundleIDs: ["com.example.editor"], browserWindows: 0)
        var evidence = rig.evidence(.shareable, apps: apps)
        #expect(evidence.savedLine == "app list saved: rules no, 2 pictures, 0 not proven")
        evidence.slots[1].apps = nil
        evidence.slots[1].seenApps = apps
        let list = ExclusionList(
            bundleIDs: ["com.example.vault"],
            hosts: ["blocked.example"],
            privateWindowMarkers: ["Private Browsing"]
        )
        evidence.rules = RecordedRules(list, checks: [])
        #expect(evidence.savedLine == "app list saved: rules yes, 2 pictures, 1 not proven")
    }

    @Test func oneLocalOnlyFrameKeepsTheWholeSegmentOutOfFrameRows() throws {
        let rig = try EvidenceRig()

        let saved = try rig.saver.save(
            rig.segment,
            evidence: rig.evidence(.localOnly(.addressUnknown))
        )

        guard case .localOnly(let movie) = saved else {
            Issue.record("expected a local-only segment, got \(saved)")
            return
        }
        #expect(try rig.database.video.frames(from: .distantPast, to: .distantFuture).isEmpty)
        #expect(rig.fileCount(under: MediaFolder.folderName) == 0)
        #expect(rig.fileCount(under: CoverageFiles.folderName) == 2)
        let local = try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
        #expect(local.map(\.offsetMilliseconds) == [10_000, 11_000])
        #expect(local.allSatisfy { $0.movie == movie && $0.restriction.isLocalOnly })
        #expect(try rig.reader.movieStore().read(movie.file) == rig.segment.movie)
        #expect(MediaLossLog(dataDirectory: rig.folder).entries().isEmpty)
    }

    @Test func onlyTheModeForEveryWindowCountsAsIt() throws {
        for (windows, isFound) in [([UInt32(0)], true), ([0, 5], true), ([5], false), ([], false)] {
            let rig = try EvidenceRig()
            var evidence = rig.evidence(.localOnly(.addressUnknown))
            for index in evidence.slots.indices
            where evidence.slots[index].restriction.isLocalOnly {
                evidence.slots[index].affectedWindows = windows
            }
            _ = try rig.saver.save(rig.segment, evidence: evidence)
            func found(_ from: Double, _ to: Double) throws -> Bool {
                try rig.reader.savedEveryWindow(
                    from: rig.start.addingTimeInterval(from),
                    to: rig.start.addingTimeInterval(to)
                )
            }
            #expect(try found(0, 60) == isFound)
            #expect(try found(12, 60) == isFound)
            #expect(try !found(0, 5))
            #expect(try !found(301, 400))
            #expect(try !found(60, 0))
        }
    }

    @Test func evidenceThatDisagreesWithTheKeptFramesSavesNothing() throws {
        let rig = try EvidenceRig()
        var evidence = rig.evidence(.localOnly(.addressUnknown))
        evidence.slots.removeLast()

        #expect(throws: CoverageProblem.evidenceMismatch) {
            try rig.saver.save(rig.segment, evidence: evidence)
        }
        #expect(try rig.database.video.segments(from: .distantPast, to: .distantFuture).isEmpty)
        #expect(rig.fileCount(under: MediaFolder.folderName) == 0)
        #expect(rig.fileCount(under: CoverageFiles.folderName) == 0)
        #expect(MediaLossLog(dataDirectory: rig.folder).entries().count == 1)
    }

    @Test func plainSaveStillWritesNoPage() throws {
        let rig = try EvidenceRig()

        let segment = try rig.saver.save(rig.segment)

        #expect(rig.fileCount(under: CoverageFiles.folderName) == 0)
        #expect(rig.fileCount(under: MediaFolder.folderName) == 1)
        #expect(segment.displayID == 1 && segment.width == 64 && segment.height == 36)
        #expect(segment.startedAt == rig.start && segment.endedAt == rig.start + 300)
        let frames = try rig.database.video.frames(from: .distantPast, to: .distantFuture)
        #expect(frames.map(\.offsetMilliseconds) == [10_000, 11_000])
        #expect(frames.map(\.capturedAt) == rig.frames.map(\.capturedAt))
        let frame = try #require(frames.first)
        #expect(frame.videoSegmentID == segment.id)
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unknownProvenance))
    }
}
