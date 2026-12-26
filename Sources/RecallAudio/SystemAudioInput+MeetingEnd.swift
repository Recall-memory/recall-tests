import Foundation

extension SystemAudioInput {
    func finishMeeting() -> Int? {
        lock.withLock {
            guard let generation = meeting.finish() else { return nil }
            let hearing =
                filter != nil && filter != .hearingNothing && filterTask == nil
                && appliedFilter == filter && !surveyCalls.anyOverdue
            heldAtEnd = hearing ? held.heldSeconds : nil
            filter = nil
            markSilence()
            return generation
        }
    }

    func endingThrough(generation: Int) -> ContinuousClock.Instant? {
        meeting.endingThrough(generation: generation)
    }

    func endingPermission(generation: Int) -> AudioSavePermission {
        AudioSavePermission(automatic: true) { [self] in allowsEnding(generation: generation) }
    }

    func closeMeetingEnd(generation: Int) {
        lock.withLock {
            guard endingSession != nil else { return }
            endingSession = nil
            sessionAway = { true }
        }
        meeting.closeEnding(generation: generation)
    }

    func stopAtMeetingEnd(generation: Int) async -> MeetingEndCheck {
        let (waiting, events, deliver, away, whole, unclearAtEnd, ended) = lock.withLock {
            defer { held = HeldSystemAudio() }
            return (
                held, windowEventTimes, onSamples, sessionAway, heldAtEnd == held.heldSeconds,
                unclearSession == session, session
            )
        }
        var tail = waiting
        defer { ledger.dropped(.stopped, tail.dropAll()) }
        guard let current = await resetSession(),
            endingThrough(generation: generation) != nil
        else { return .unsafe }
        lock.withLock {
            guard session == current else { return }
            endingSession = current
            sessionAway = away
        }
        let surveyedAt = now()
        let checked = await surveyedFilter(surveyedAt: surveyedAt, session: current)
        if case .failure(let error) = checked, !(error is CancellationError) {
            endCall(generation, because: .checkFailed)
        }
        guard case .success((.only, let note)) = checked, allowsEnding(generation: generation)
        else { return .unsafe }
        let refusedAtEnd = lock.withLock { refusedSession == ended }
        if unclearAtEnd || refusedAtEnd { ledger.dropped(.surveyFailed, tail.dropUncleared()) }
        if let unclear = note.unclearUntil {
            ledger.dropped(.surveyFailed, tail.drop(heardBefore: unclear))
        }
        let changed = events.filter { $0 <= surveyedAt }.min()
        let (released, dropped) = tail.release(surveyedAt: surveyedAt, suspectFrom: changed)
        ledger.dropped(dropped)
        ledger.released(released.reduce(0) { $0 + $1.seconds })
        if let deliver { released.forEach(deliver) }
        let missed = tail.missedSound || lock.withLock { held.missedSound }
        return whole && !missed ? .complete : .partial
    }

    private func allowsEnding(generation: Int) -> Bool {
        let (epoch, away, current) = lock.withLock {
            (streamEpoch, sessionAway, endingSession == session)
        }
        return current && !away() && audioEpoch() == epoch && !savedControl().paused
            && source.permission() == .granted
            && meeting.allows(generation, ending: true)
    }
}
