import AppKit
import Foundation

struct SurveyWithoutAnswer: Error {}

extension SystemAudioInput {
    func startRefreshing(session current: Int) {
        guard let refreshInterval else { return }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: refreshInterval)
                guard !Task.isCancelled else { return }
                await self?.refreshFilter(session: current)
            }
        }
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.refreshFilter(session: current) }
        }
        let installed = lock.withLock {
            guard session == current else { return false }
            refreshTask = task
            launchObserver = observer
            return true
        }
        if !installed {
            task.cancel()
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func refreshFilter(session expected: Int? = nil) async {
        let first = lock.withLock { () -> Int? in
            guard filter != nil, expected == nil || expected == session else { return nil }
            guard !surveying else {
                surveyAgain = true
                return nil
            }
            surveying = true
            return session
        }
        guard let first else { return }
        var again = true
        while again {
            await surveyOnce(session: first)
            again = lock.withLock {
                guard session == first else { return false }
                let more = surveyAgain && filter != nil
                surveyAgain = false
                surveying = more
                return more
            }
        }
    }

    private func surveyOnce(session current: Int) async {
        let surveyedAt = now()
        let (generation, resuming, epoch, gaveUp) = lock.withLock {
            (
                session == current ? captureGeneration : nil, needsFilterSurvey && !updateInFlight,
                streamEpoch, session == current && surveyCalls.giveUp(at: surveyedAt)
            )
        }
        guard let generation else { return }
        guard !gaveUp else {
            reportStop(
                SystemAudioNotResponding().description,
                session: current,
                because: .checkFailed
            )
            return
        }
        guard audioEpoch() == epoch,
            allowsMeetingAudio(generation: generation, checkingManualPermission: true)
        else {
            reportStop(
                "meeting permission unavailable",
                session: current,
                discardHeld: true,
                because: .paused
            )
            return
        }
        ledger.surveys.begin()
        defer {
            if lock.withLock({ session == current }) { ledger.surveys.finish() }
        }
        let next: SystemAudioFilter
        let note: SurveyNote
        switch await surveyedFilter(surveyedAt: surveyedAt, session: current) {
        case .success(let found): (next, note) = found
        case .failure(let error):
            failClosed(because: error, session: current)
            return
        }
        guard lock.withLock({ session == current }) else { return }
        guard audioEpoch() == epoch,
            allowsMeetingAudio(generation: generation, checkingManualPermission: true)
        else {
            reportStop(
                "meeting permission unavailable",
                session: current,
                discardHeld: true,
                because: .paused
            )
            return
        }
        ledger.surveys.phase("filter update")
        let change = lock.withLock { () -> (tightening: Bool, update: Task<Void, Never>?)? in
            guard session == current, let previous = filter else { return nil }
            self.note = note.text
            noteDetails = note.details
            let time = now()
            if forcedMute && !note.forcedMute {
                ledger.dropped(.silenced, held.drop(heardBefore: time))
            }
            forcedMute = note.forcedMute
            unclearSession = nil
            refusedSession = nil
            if note.unclearUntil != nil {
                ledger.dropped(.surveyFailed, held.drop(heardBefore: time))
                edge.away()
            }
            replaceGuards(with: note.guards, at: time)
            let stillSilent = previous == .hearingNothing && next == .hearingNothing
            if !stillSilent || silencedForPlayback != note.forPlayback {
                silencedBy = note.forPlayback ? .surveyLoud : .silenced
            }
            silencedForPlayback = note.forPlayback
            filter = next
            if next != .hearingNothing { silenceIfUnsafe() }
            markSilence()
            let underlying = note.playbackExclusions.map(SystemAudioFilter.leavingOut) ?? next
            let newlyExcluded =
                underlying != .hearingNothing && underlying.leavesOutMore(than: lastAudibleFilter)
            let tightening = next.leavesOutMore(than: previous) || newlyExcluded
            return (tightening, scheduleFilterUpdate(resuming: resuming))
        }
        guard let change else { return }
        remember(note, session: current)
        await change.update?.value
        if change.tightening {
            let settled = now() + HeldSystemAudio.filterSettleTime
            lock.withLock {
                if session == current { ledger.dropped(.settling, held.drop(heardBefore: settled)) }
            }
            return
        }
        let (released, deliver) = lock.withLock {
            () -> ([AudioSamples], (@Sendable (AudioSamples) -> Void)?) in
            guard session == current, filter != nil else { return ([], nil) }
            let unclearSince = meeting.unclearSince
            guard allowsMeetingAudio(generation: captureGeneration) else {
                ledger.dropped(.silenced, held.dropAll())
                return ([], nil)
            }
            guard filter != .hearingNothing || silencedForPlayback else {
                ledger.dropped(silencedBy, held.dropAll())
                return ([], nil)
            }
            let suspectFrom = windowEventTimes.filter { $0 <= surveyedAt }.min()
            windowEventTimes.removeAll { $0 <= surveyedAt }
            let (released, dropped) = held.release(
                surveyedAt: surveyedAt,
                suspectFrom: suspectFrom,
                dropping: playbackRanges(),
                unclearSince: unclearSince
            )
            ledger.dropped(dropped)
            ledger.released(released.reduce(0) { $0 + $1.seconds })
            return (released, onSamples)
        }
        if let deliver {
            released.forEach(deliver)
        }
        lookForStuckCapture(session: current)
    }

    func scheduleFilterUpdate(resuming: Bool = false) -> Task<Void, Never>? {
        if let filterTask { return filterTask }
        guard sourceStarted, let filter, appliedFilter != filter else { return nil }
        spare?.end()
        guard !needsFilterSurvey || resuming else { return nil }
        let current = session
        if let updateCall, updateCall.session != current,
            now() - updateCall.began >= FilterUpdateCall.patience
        {
            self.updateCall = nil
        }
        guard !updateInFlight else {
            needsFilterSurvey = true
            appliedFilter = nil
            selfExcludedSince = nil
            ledger.dropped(.settling, held.dropAll())
            blockedRestart = Task { [weak self, waitForBlockedUpdate] in
                await waitForBlockedUpdate()
                guard !Task.isCancelled else { return }
                self?.reportStop(
                    Self.blockedUpdate,
                    session: current,
                    onlyIfBlocked: true,
                    because: .filterNotApplied
                )
            }
            return nil
        }
        let task = Task { await self.applyFilters(session: current) }
        filterTask = task
        return task
    }

    private func beginFilterUpdate(
        session current: Int
    ) -> (target: SystemAudioFilter, call: Int)? {
        lock.withLock {
            guard session == current, let filter, !updateInFlight else { return nil }
            guard meeting.allows(captureGeneration) else {
                filterTask = nil
                return nil
            }
            updatesBegun += 1
            updateCall = FilterUpdateCall(id: updatesBegun, session: current, began: now())
            return (filter, updatesBegun)
        }
    }

    private func finishFilterUpdate(_ call: Int, session current: Int) {
        lock.withLock {
            guard updateCall?.id == call else { return }
            updateCall = nil
            guard session != current, needsFilterSurvey, filter != nil else { return }
            blockedRestart?.cancel()
            blockedRestart = nil
            if surveying {
                surveyAgain = true
            } else {
                let replacement = session
                Task { [weak self] in await self?.refreshFilter(session: replacement) }
            }
        }
    }

    private func canUpdateFilter(session current: Int) -> Bool {
        lock.withLock {
            session == current && filter != nil && audioEpoch() == streamEpoch
                && meeting.allows(captureGeneration)
        }
    }

    private func updateFilter(
        _ target: SystemAudioFilter,
        call: Int,
        session current: Int
    ) async -> SurveyOutcome<Void> {
        let update = Task { [weak self, source] in
            defer { self?.finishFilterUpdate(call, session: current) }
            guard !Task.isCancelled, self?.canUpdateFilter(session: current) == true else {
                throw CancellationError()
            }
            try await source.update(session: current, filter: target)
        }
        return await withTaskCancellationHandler {
            let outcome = await filterDeadline.run { try await update.value }
            if case .timedOut = outcome { update.cancel() }
            return outcome
        } onCancel: {
            update.cancel()
        }
    }

    private func applyFilters(session current: Int) async {
        while let (target, call) = beginFilterUpdate(session: current) {
            let applied: SystemAudioFilter?
            var ownLeftOut = false
            let outcome = await updateFilter(target, call: call, session: current)
            guard lock.withLock({ session == current && filter != nil }) else { return }
            switch outcome {
            case .timedOut:
                reportStop(Self.blockedUpdate, session: current, because: .filterNotApplied)
                return
            case .finished:
                guard source.permission() == .granted else {
                    reportStop(
                        "system audio permission unavailable",
                        session: current,
                        discardHeld: true,
                        because: .noPermission
                    )
                    return
                }
                applied = target
                ownLeftOut = leavesOutOwnApp(session: current)
                Self.log(target)
            case .failed(let error):
                applied = nil
                Self.logFailure(error)
            }
            let (changed, restart) = lock.withLock { () -> (Bool, Bool) in
                guard session == current, filter != nil else { return (false, false) }
                if let applied {
                    if appliedFilter == nil, needsFilterSurvey || applied != .hearingNothing {
                        let settled = now() + HeldSystemAudio.filterSettleTime
                        ledger.dropped(.settling, held.drop(heardBefore: settled))
                    }
                    needsFilterSurvey = false
                    if applied != .hearingNothing { lastAudibleFilter = applied }
                } else {
                    ledger.dropped(.settling, held.dropAll())
                }
                if !ownLeftOut {
                    selfExcludedSince = nil
                } else if selfExcludedSince == nil {
                    selfExcludedSince = now() + HeldSystemAudio.filterSettleTime
                }
                appliedFilter = applied
                failedUpdates = applied == nil ? failedUpdates + 1 : 0
                let exhausted = failedUpdates == Self.failedUpdatesBeforeRestart
                if filter != target { return (true, exhausted) }
                filterTask = nil
                if applied == nil {
                    note = "silenced: the system audio filter could not be updated"
                }
                return (false, exhausted)
            }
            if restart {
                reportStop(
                    "the system audio filter could not be updated",
                    session: current,
                    because: .filterNotApplied
                )
            }
            if !changed { return }
        }
    }

    static let failedUpdatesBeforeRestart = 3

    func remember(_ note: SurveyNote, session current: Int) {
        let line = note.logLine
        let changed = lock.withLock {
            guard session == current, loggedSurvey != line else { return false }
            loggedSurvey = line
            return true
        }
        if changed { logSurvey(line) }
    }

    func surveyedFilter(
        surveyedAt: ContinuousClock.Instant,
        session current: Int
    ) async -> Result<(SystemAudioFilter, SurveyNote), any Error> {
        let survey: Int
        do {
            survey = try await beginSurvey(session: current)
        } catch {
            countSurvey(session: current) {
                $0.record(
                    error is SurveyStillRunning ? SurveyOutcome<Void>.timedOut : .failed(error)
                )
            }
            return .failure(error)
        }
        let outcome = await deadline.run { [weak self] in
            defer { self?.surveyEnded(survey, session: current) }
            try Task.checkCancellation()
            guard self?.inspectionGeneration(session: current) != nil else {
                throw CancellationError()
            }
            self?.ledger.surveys.phase("window list")
            let apps: [ListedApp]
            do {
                guard let source = self?.source else { throw CancellationError() }
                self?.countSurvey(session: current) { $0.listing.attempts += 1 }
                let start = self?.reportsSurveyCounts == true ? self?.now() : nil
                defer {
                    if let start, let self {
                        let elapsed = now() - start
                        countSurvey(session: current) { $0.listing.finish(elapsed) }
                    }
                }
                let listed = try await source.listedApps(session: current)
                apps =
                    self?.needsAnotherLook(at: listed, session: current) == true
                    ? try await source.listedApps(session: current) : listed
            }
            try Task.checkCancellation()
            guard let generation = self?.inspectionGeneration(session: current),
                let silencedApps = self?.privacyCheck(for: generation)
            else { throw CancellationError() }
            self?.ledger.surveys.phase("privacy check")
            self?.countSurvey(session: current) { $0.privacy.attempts += 1 }
            let start = self?.reportsSurveyCounts == true ? self?.now() : nil
            let approved = self?.meeting.app(for: generation)
            var silence = await silencedApps()
            self?.noteRefusal(of: approved, among: apps, silence: silence, session: current)
            var unclearUntil: ContinuousClock.Instant?
            if self?.needsAnotherLook(
                at: silence,
                among: apps,
                generation: generation,
                session: current
            ) == true {
                try Task.checkCancellation()
                guard self?.inspectionGeneration(session: current) == generation else {
                    throw CancellationError()
                }
                silence = await silencedApps()
                unclearUntil = self?.now()
            }
            guard let self else { throw CancellationError() }
            if let start {
                let elapsed = now() - start
                countSurvey(session: current) { $0.privacy.finish(elapsed) }
            }
            try Task.checkCancellation()
            guard inspectionGeneration(session: current) == generation else {
                throw CancellationError()
            }
            if silence.wasNotChecked, meeting.includesPrivateWindows(generation) {
                throw SurveyWithoutAnswer()
            }
            var found = try filter(
                for: apps,
                silence: silence,
                generation: generation,
                surveyedAt: surveyedAt,
                session: current
            )
            found.1.unclearUntil = unclearUntil
            return found
        }
        if case .timedOut = outcome {
            lock.withLock {
                surveyCalls.passDeadline(survey, at: now())
                if surveyCalls.anyOverdue {
                    surveyWaiter?.finish()
                    surveyWaiter = nil
                } else if session == current, filter != nil {
                    ledger.dropped(.surveyFailed, held.drop(heardBefore: now()))
                    if refreshInterval != nil { surveyAgain = true }
                }
            }
        }
        if case .finished = outcome { lock.withLock { surveyCalls.answered() } }
        countSurvey(session: current) { $0.record(outcome) }
        return switch outcome {
        case .finished(let found): .success(found)
        case .failed(let error): .failure(error)
        case .timedOut: .failure(SurveyTimedOut())
        }
    }

    private func privacyCheck(for generation: Int) -> SilencedApps {
        guard meeting.includesPrivateWindows(generation),
            let inBrowserCall = silencedAppsInBrowserCall,
            let browser = meeting.app(for: generation)
        else { return silencedApps }
        return { await inBrowserCall(browser.bundleID, browser.processID) }
    }

    private func beginSurvey(session current: Int) async throws -> Int {
        let survey = lock.withLock { surveyCalls.next() }
        while true {
            let wait = try lock.withLock { () throws -> AsyncStream<Void>? in
                guard session == current, !Task.isCancelled else { throw CancellationError() }
                if filter == nil { _ = surveyCalls.giveUp(at: now()) }
                guard !surveyCalls.anyOverdue else { throw SurveyStillRunning() }
                if surveyCalls.beginIfIdle(survey) { return nil }
                let pair = AsyncStream<Void>.makeStream()
                surveyWaiter = pair.continuation
                return pair.stream
            }
            guard let wait else { return survey }
            var iterator = wait.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled {
                lock.withLock {
                    if session == current { surveyWaiter = nil }
                }
                throw CancellationError()
            }
        }
    }

    private func surveyEnded(_ survey: Int, session current: Int) {
        let resurvey = lock.withLock {
            surveyWaiter?.finish()
            surveyWaiter = nil
            guard surveyCalls.end(survey), session == current, filter != nil else { return false }
            ledger.dropped(.surveyFailed, held.drop(heardBefore: now()))
            return refreshInterval != nil
        }
        if resurvey { Task { [weak self] in await self?.refreshFilter(session: current) } }
    }

    private func failClosed(because error: any Error, session current: Int) {
        let generation = lock.withLock { session == current ? captureGeneration : nil }
        if error is CancellationError
            || !(meeting.isManual || generation.map(meeting.includesPrivateWindows) == true)
        {
            reportStop(
                "privacy check failed",
                session: current,
                discardHeld: true,
                because: error is CancellationError ? .paused : .checkFailed
            )
        }
        let refused = error is SurveyStillRunning
        let reason = error is SurveyTimedOut || refused ? "did not finish" : "failed"
        lock.withLock {
            guard session == current else { return }
            spare?.end()
            note = "silenced: the privacy check \(reason)"
            noteDetails = []
            let hasEnded = error is CancellationError && meeting.isEnding
            ledger.dropped(.surveyFailed, hasEnded ? held.dropUncleared() : held.dropAll())
        }
        guard !refused else { return }
        AudioLog.logger.error("system audio survey \(reason, privacy: .public)")
    }

    private func needsAnotherLook(at listed: [ListedApp], session current: Int) -> Bool {
        guard !meeting.isManual, let generation = inspectionGeneration(session: current),
            let app = meeting.app(for: generation),
            let problem = CallStop.inRecordingList(app, listed)
        else { return false }
        logSurvey("call app looked up again: \(problem.rawValue)")
        return true
    }

    private func needsAnotherLook(
        at silence: AudioSilence,
        among apps: [ListedApp],
        generation: Int,
        session current: Int
    ) -> Bool {
        guard !meeting.isManual, let app = meeting.app(for: generation),
            CallStop.inRecordingList(app, apps) == nil, silence.mayClearUp(for: app)
        else { return false }
        lock.withLock { if session == current { unclearSession = current } }
        logSurvey("unreadable window looked up again")
        return true
    }

    func noteRefusal(
        of app: ListedApp?,
        among apps: [ListedApp],
        silence: AudioSilence,
        session current: Int
    ) {
        guard !meeting.isManual, let app,
            silence.everything || refusal(of: app, among: apps, silence: silence) != nil
        else { return }
        lock.withLock { refusedSession = max(refusedSession ?? current, current) }
    }

    private func refusal(
        of app: ListedApp,
        among apps: [ListedApp],
        silence: AudioSilence
    ) -> CallStop? {
        if let problem = CallStop.inRecordingList(app, apps) { return problem }
        func covers(_ silenced: Set<String>) -> Bool {
            !SystemAudioExclusions.processIDs(
                running: [(app.processID, app.bundleID)],
                silenced: silenced
            ).isEmpty
        }
        if covers(silence.bundleIDs) { return .excluded }
        return covers(Set(silence.whilePlaying.map(\.bundleID))) ? .window : nil
    }

    private func filter(
        for apps: [ListedApp],
        silence: AudioSilence,
        generation: Int,
        surveyedAt: ContinuousClock.Instant,
        session current: Int
    ) throws -> (SystemAudioFilter, SurveyNote) {
        if silence.everything {
            endCall(
                generation,
                because: .everySound,
                found: silence.findingsForEverySound,
                isBlockedSite: silence.isBlockedSite
            )
            let text = "silenced: \(silence.reason ?? "privacy")"
            return (
                .hearingNothing,
                SurveyNote(
                    text: text,
                    details: silence.details,
                    guards: silence.whilePlaying,
                    forcedMute: true
                )
            )
        }
        if !meeting.isManual {
            let approved = meeting.app(for: generation)
            let problem =
                approved.map { refusal(of: $0, among: apps, silence: silence) } ?? .notConfirmed
            guard let app = approved, problem == nil else {
                endCall(
                    generation,
                    because: problem ?? .notConfirmed,
                    found: approved.flatMap {
                        problem == .window ? silence.findings(for: $0) : nil
                    } ?? []
                )
                return (
                    .hearingNothing, SurveyNote(text: "silenced: meeting permission unavailable")
                )
            }
            return (.only(app), SurveyNote(text: "meeting app audio", details: silence.details))
        }
        let running = runningApps()
        let unlisted = Set(
            SystemAudioExclusions.unlistedSilencedApps(
                running: running.map(\.bundleID),
                listed: apps.map(\.bundleID),
                silenced: silence.bundleIDs
            ).map { $0.lowercased() }
        )
        var excluded = SystemAudioExclusions.processIDs(
            running: apps.map { ($0.processID, $0.bundleID) },
            silenced: silence.bundleIDs
        )
        if let ownApp, apps.contains(ownApp) { excluded.insert(ownApp.processID) }
        let wanted =
            silence.whilePlaying
            + running.filter { unlisted.contains($0.bundleID.lowercased()) }
            .map(PlaybackSilence.excludedWithNoWindow)
        ledger.surveys.phase("sound processes")
        let (unmapped, loud) = try checkPlayback(
            of: wanted,
            surveyedAt: surveyedAt,
            session: current
        )
        guard !wanted.isEmpty else {
            return (.leavingOut(excluded), SurveyNote(text: nil, details: silence.details))
        }
        if !unmapped.isEmpty {
            let text = "silenced: " + Array(Set(unmapped)).sorted().joined(separator: "; ")
            return (.hearingNothing, SurveyNote(text: text, details: silence.details))
        }
        if !loud.isEmpty {
            let text = "silenced: " + loud.map(\.playingLine).joined(separator: "; ")
            return (
                .hearingNothing,
                SurveyNote(
                    text: text,
                    details: silence.details,
                    guards: wanted,
                    playbackExclusions: excluded
                )
            )
        }
        let text = wanted.map(\.waitingLine).joined(separator: "; ")
        return (
            .leavingOut(excluded),
            SurveyNote(text: text, details: silence.details, guards: wanted)
        )
    }

    func markSilence() {
        ledger.leavingOutEverything(because: filter == .hearingNothing ? silencedBy : nil)
    }

    static func log(_ filter: SystemAudioFilter) {
        switch filter {
        case .leavingOut(let excluded):
            AudioLog.logger.log("system audio filter: leaving out \(excluded.count) apps")
        case .only:
            AudioLog.logger.log("system audio filter: one approved app")
        case .hearingNothing:
            AudioLog.logger.log("system audio filter: leaving out every app")
        }
    }

    static func logFailure(_ error: any Error) {
        AudioLog.logger.error(
            "system audio filter not updated: \(String(describing: error), privacy: .public)"
        )
    }
}

struct SurveyStillRunning: Error, CustomStringConvertible {
    var description: String { SurveyTimedOut().description }
}

struct SurveyNote: Equatable, Sendable {
    var text: String?
    var details: [String] = []
    var guards: [PlaybackSilence] = []
    var playbackExclusions: Set<Int32>?
    var forcedMute = false
    var unclearUntil: ContinuousClock.Instant?

    var forPlayback: Bool { playbackExclusions != nil }

    var logLine: String {
        (["system audio survey: \(text ?? "nothing silenced")"] + details).joined(separator: "; ")
    }
}
