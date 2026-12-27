import Foundation
import RecallCore
import RecallStorage

extension FrameRecorder {
    func handle(_ checked: CheckedFrame) async {
        var frame = checked.frame
        if session == nil {
            frame.apps = nil
            frame.shareApps = nil
        }
        counts.seen += 1
        if let discardedUntil, frame.earliestCapture <= discardedUntil { return }
        if checked.capturedWhileAway || isAway() {
            keeper.forgetThumbnail(displayID: frame.displayID)
            recentFrames?.forget(displayID: frame.displayID)
            counts.droppedWhileAway += 1
            ledger.dropped(.away, at: frame.heldAt)
            return
        }
        if let reason = checked.blockedBy {
            keeper.forgetThumbnail(displayID: frame.displayID)
            recentFrames?.forget(displayID: frame.displayID)
            counts.droppedForPrivacy += 1
            let drop = FrameDrop.front(reason)
            ledger.dropped(drop, at: frame.heldAt)
            if drop == .frontChanged { missed?.droppedLate(frame) }
            privacySkip.blocked(app: checked.blockedApp, at: frame.capturedAt, drop: drop)
            if session != nil {
                openSegments[frame.displayID]?.noteBlocked(
                    BlockReason(reason),
                    at: frame.capturedAt
                )
            }
            return
        }
        if frame.visibility.isLocalOnly && session == nil {
            keeper.forgetThumbnail(displayID: frame.displayID)
            recentFrames?.forget(displayID: frame.displayID)
            counts.droppedForPrivacy += 1
            ledger.dropped(.browserAddressUnavailable, at: frame.heldAt)
            return
        }
        guard videoGap.hold == nil else { return }
        privacySkip.allowed()
        guard !frame.hasNothingToSee else {
            keeper.forgetThumbnail(displayID: frame.displayID)
            recentFrames?.forget(displayID: frame.displayID)
            ledger.dropped(.nothingToSee, at: frame.heldAt)
            missed?.droppedLate(frame)
            return
        }
        guard let thumbnail = LumaThumbnail(pixelBuffer: frame.pixelBuffer) else {
            lastFailure = "unexpected pixel format"
            return
        }
        let localOnly = frame.visibility.isLocalOnly
        if localOnlyDisplays.contains(frame.displayID) != localOnly {
            keeper.forgetThumbnail(displayID: frame.displayID)
        }
        if ownWindowDisplays[frame.displayID] != frame.ownWindow {
            keeper.forget(displayID: frame.displayID)
        }
        let changed = keeper.changedFraction(thumbnail, displayID: frame.displayID)
        let requested = frame.origin == .snapshot && !keeper.steady
        guard
            keeper.shouldKeep(
                changed: changed,
                displayID: frame.displayID,
                at: frame.capturedAt,
                requested: requested
            )
        else {
            counts.countSkipped(changed)
            LossDiary.shared.note(
                .unneeded, changed == 0 ? "nothing changed" : "hardly changed or too soon",
                at: frame.heldAt
            )
            return
        }
        let discardsBefore = discardCount
        let previous = keeper.lastKeptAt(displayID: frame.displayID)
        do {
            guard try await append(frame, localOnly: localOnly), discardCount == discardsBefore
            else { return }
            keeper.markKept(
                thumbnail,
                displayID: frame.displayID,
                at: frame.capturedAt,
                requested: requested
            )
            ownWindowDisplays[frame.displayID] = frame.ownWindow
            if openSegments[frame.displayID] == nil, OpenSegment.savesEveryWindow(frame.visibility)
            {
                keeper.forgetThumbnail(displayID: frame.displayID)
            }
            if localOnly {
                localOnlyDisplays.insert(frame.displayID)
                recentFrames?.forget(displayID: frame.displayID)
            } else {
                localOnlyDisplays.remove(frame.displayID)
                if capturing && videoGap.hold == nil && !isAway() { recentFrames?.keep(frame) }
            }
            counts.kept += 1
            LossDiary.shared.note(.saved, frame.origin.rawValue, at: frame.heldAt)
            pictureKept()
            if keeper.steady { counts.countSteady(frame, changed: changed, after: previous) }
        } catch {
            lastFailure = "could not encode a frame: \(error)"
        }
    }

    private func append(_ frame: ScreenFrame, localOnly: Bool) async throws -> Bool {
        if let open = openSegments[frame.displayID] {
            if !open.accepts(frame, maxDuration: segmentDuration) || open.localOnly != localOnly {
                openSegments[frame.displayID] = nil
                await save(open, endingAt: frame.capturedAt)
                if let discardedUntil, frame.earliestCapture <= discardedUntil { return false }
            } else if cutsEarly(frame, after: open) {
                openSegments[frame.displayID] = nil
                saveEarly([open], endingAt: frame.capturedAt)
            }
        }
        if openSegments[frame.displayID] == nil {
            settlingEnds(displayID: frame.displayID, at: frame.capturedAt)
        }
        guard videoGap.hold == nil else { return false }
        guard openSegments[frame.displayID] != nil || !hasTooManyStuck else {
            throw EncoderTrouble.tooManyStuck
        }
        let segment =
            try openSegments[frame.displayID]
            ?? OpenSegment(
                startingWith: frame,
                localOnly: localOnly,
                session: localOnly || trialInEffect.keepsEvidenceOfUnmarkedPictures
                    ? session : nil,
                coverage: liveCoverage,
                makeEncoder: makeEncoder
                    ?? (keeper.steady ? makeSteadyHEVCEncoder : makeHEVCEncoder)
            )
        if openSegments[frame.displayID] == nil { renewLater(segment) }
        openSegments[frame.displayID] = segment
        appending.insert(ObjectIdentifier(segment))
        defer { appending.remove(ObjectIdentifier(segment)) }
        return try await appended(frame, to: segment)
    }

    func saveOpenSegments(endingAt end: Date) async {
        let discardsBefore = closingDiscards
        await finishEarlySaves()
        let segments = openSegments.values
        openSegments = [:]
        let isPaused = isSavedPaused
        for segment in segments {
            guard closingDiscards == discardsBefore, !isPaused else {
                segment.cancel()
                continue
            }
            await close(segment, endingAt: end)
        }
        await savesFinished()
    }

    func steadyLine() async -> String? {
        guard keeper.steady, capturing, let source = await source.steadyCounts() else {
            return nil
        }
        let gap = counts.longestKeptGap.formatted(.number.precision(.fractionLength(1)))
        return source.line
            + ", kept \(counts.kept) (\(counts.keptUnchanged) unchanged, "
            + "\(counts.keptFromSnapshots) filled), longest kept gap \(gap) s"
    }

    func savesFinished() async {
        await saving?.value
    }

    func discardOpenSegments() {
        closingDiscards += 1
        dropOpenSegments()
    }

    func dropOpenSegments() {
        discardCount += 1
        if !openSegments.isEmpty {
            let from = now().addingTimeInterval(-CoverageLimits.maxSegmentSpan)
            liveCoverage?.forgetStops(from: from)
        }
        for segment in openSegments.values {
            segment.cancel()
        }
        openSegments = [:]
        discardEarlySaves()
    }

    private var isSavedPaused: Bool { savedControl?().paused == true }

    static let deleteReach: TimeInterval = 5

    private func isDeletionWaiting(forVideoFrom start: Date) -> Bool {
        guard let request = savedControl?().discardBuffersRequestedAt, request != answeredDelete
        else { return false }
        return request.addingTimeInterval(Self.deleteReach) > start
    }

    func save(_ segment: OpenSegment, endingAt end: Date, holdsQueue: Bool = true) async {
        guard !isSavedPaused else {
            segment.cancel()
            return
        }
        await close(segment, endingAt: end, holdsQueue: holdsQueue)
    }

    private func close(
        _ segment: OpenSegment,
        endingAt end: Date,
        holdsQueue: Bool = true
    ) async {
        guard !segment.frames.isEmpty, !segment.localOnly || segment.session != nil else {
            segment.cancel()
            return
        }
        let discardsBefore = closingDiscards
        do {
            let closed = try await encoded(holdsQueue: holdsQueue) {
                try await segment.finish(at: end)
            }
            guard closingDiscards == discardsBefore else {
                segment.releasePending()
                return
            }
            queueSave(
                closed,
                evidence: segment.evidence(endingAt: closed.endedAt),
                pending: segment
            )
        } catch is CancellationError {
            segment.releasePending()
            return
        } catch EncoderTrouble.notAnswering {
            guard closingDiscards == discardsBefore else {
                segment.cancel()
                return
            }
            giveUp(segment, endingAt: end)
            let afterwards = hasTooManyStuck ? EncoderTrouble.tooManyStuck : .recovered
            let trouble = holdsQueue ? EncoderTrouble.notAnswering : afterwards
            lastFailure = "could not save video: \(trouble)"
        } catch {
            segment.releasePending()
            lastFailure = "could not save video: \(error)"
        }
    }

    private func queueSave(
        _ closed: ClosedSegment,
        evidence: SegmentEvidence?,
        pending segment: OpenSegment
    ) {
        let previous = saving
        let saver = saver
        let queue = saveQueue
        let context = context
        let space = videoSpace
        let deletesBefore = deletes
        let discardsBefore = bufferDiscards
        let isRetractable = evidence != nil || videoGap.hold != nil
        let mayWait = patience.ticket()
        saving = Task {
            await previous?.value
            defer { segment.releasePending() }
            let isDiscarded = { [self] in
                deletes != deletesBefore || isRetractable && bufferDiscards != discardsBefore
                    || isDeletionWaiting(forVideoFrom: closed.startedAt)
            }
            if isDiscarded() { return }
            let report: (Result<SavedSegment, any Error>, VideoSpace.Hold?, VideoSegment?) =
                await withCheckedContinuation {
                    continuation in
                    queue.async {
                        var hold: VideoSpace.Hold?
                        var deferred: VideoSegment?
                        let result = Result<SavedSegment, any Error> {
                            hold = try space.checkWrite(
                                movieBytes: closed.movie.count,
                                files: context.mediaFiles.store()
                            )
                            guard let evidence else {
                                return .shareable(
                                    try saver.save(closed) { deferred = $0 },
                                    attested: true
                                )
                            }
                            return try saver.save(
                                closed,
                                evidence: evidence,
                                mayWaitLonger: mayWait
                            ) { deferred = $0 }
                        }
                        continuation.resume(returning: (result, hold, deferred))
                    }
                }
            let (result, hold, deferred) = report
            if case .failure(let error) = result, let reason = VideoSpace.failure(error) {
                holdAfterSave(reason, unsaved: closed)
            } else if let hold {
                holdAfterSave(hold)
            }
            if isDiscarded(), let file = Self.discardedFile(of: result, deferred: deferred) {
                await remove(discarded: file)
                return
            }
            finishSave(result)
        }
    }

    private func finishSave(_ result: Result<SavedSegment, any Error>) {
        switch result {
        case .success(.shareable(let saved, let attested)):
            lastFailure = attested ? nil : "could not record coverage for saved video"
            counts.segmentsSaved += 1
            counts.bytesWritten += saved.bytes
        case .success(.localOnly(let movie)):
            lastFailure = nil
            counts.localOnlySegmentsSaved += 1
            counts.bytesWritten += movie.bytes
        case .failure(let error):
            lastFailure = "could not save video: \(error)"
        }
    }
}

extension ScreenFrame {
    var earliestCapture: ContinuousClock.Instant {
        fillTicket.map { min($0.requestedAt, heldAt) } ?? heldAt
    }
}

public struct FrameCounts: Equatable, Sendable {
    public var seen = 0
    public var kept = 0
    public var droppedForPrivacy = 0
    public var droppedWhileAway = 0
    public var segmentsSaved = 0
    public var localOnlySegmentsSaved = 0
    public var savesLeftAfterDelete = 0
    public var bytesWritten = 0
    public var skippedUnchanged = 0
    public var skippedTinyChange = 0
    public var skippedSmallChange = 0
    public var keptUnchanged = 0
    public var keptFromSnapshots = 0
    public var longestKeptGap: TimeInterval = 0

    public init() {}

    mutating func countSteady(_ frame: ScreenFrame, changed: Double?, after previous: Date?) {
        if changed == 0 { keptUnchanged += 1 }
        if frame.origin == .snapshot { keptFromSnapshots += 1 }
        if let previous {
            longestKeptGap = max(longestKeptGap, frame.capturedAt.timeIntervalSince(previous))
        }
    }

    mutating func countSkipped(_ changedFraction: Double?) {
        guard let changedFraction else { return }
        if changedFraction == 0 {
            skippedUnchanged += 1
        } else if changedFraction < 0.000_2 {
            skippedTinyChange += 1
        } else if changedFraction < FrameKeeper.defaultMinChangedFraction {
            skippedSmallChange += 1
        }
    }
}
