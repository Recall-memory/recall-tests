import AppKit
import RecallCore
import RecallKit
import RecallStorage

extension AppDelegate {
    func attachLifecycle() {
        meetingNotes.deleteRequest = { [weak self] in
            try self?.controller.control.read().discardBuffersRequestedAt
        }
        lifecycleCoordinator.onChange = { [weak self] status in self?.lifecycleChanged(status) }
        lifecycleCoordinator.attach(sessionWatcher)
    }

    private func lifecycleChanged(_ status: LifecycleStatus) {
        if status.asleep || awayGate.isAway || awayGate.stopsAudio { interruptMeetings() }
        if contextRange.enabled {
            if status.asleep || awayGate.isAway || awayGate.stopsAudio {
                contextRange.suspend()
            } else {
                contextRange.refreshAvailability()
            }
        }
        if status.asleep || awayGate.isAway { searchPanel.sessionEnded() }
        updateRemoteAccess(controller.state, asleep: status.asleep)
        visualSharing.sessionChanged(locked: status.asleep || awayGate.isAway)
        let previous = statusWriter.lifecycle
        statusWriter.lifecycle = status
        if status.at != previous?.at, let line = status.transitionLine {
            logger.log(
                "\(line, privacy: .public); \(status.subsystemLine, privacy: .public)"
            )
            if status.lastTransition == SystemEvent.wake.rawValue {
                statusWriter.loginItem = nil
                doHousekeeping()
            }
        }
        if let note = status.note, note != previous?.note {
            logger.log("\(note, privacy: .public)")
        }
        let away = awayGate.stopsAudio
        let stillClosing = status.stillStopping ?? []
        if controller.state.isAway != away || controller.state.isAsleep != status.asleep
            || controller.state.stillClosing != stillClosing
            || controller.state.isPausing != lifecycleCoordinator.isPausing
        {
            controller.update {
                $0.isAway = away
                $0.isAsleep = status.asleep
                $0.stillClosing = stillClosing
                $0.isPausing = lifecycleCoordinator.isPausing
            }
        } else {
            statusWriter.write(controller.state)
        }
        refreshSourceLines()
        reopenMeetingNotes()
    }

    func followSimulation(_ state: RecordingState) {
        lifecycleCoordinator.handleSimulation(
            state.simulation,
            refusal: TestHooks.refusal(dataDirectory: dataDirectory)
        )
    }

    func doHousekeeping() {
        noteMenuBarItem()
        updateAppHides()
        noteMissingSettings()
        stopIfDatabaseIsGone()
        stopIfNothingCanBeSaved()
        if controller.state.hasEverSaved == false, let database = context?.database {
            Task { await controller.noticeFirstSave(in: database) }
        }
        lifecycleCoordinator.reconcile()
        updateRemoteAccess(controller.state)
        if lifecycleCoordinator.running, !awayGate.stopsAudio,
            !controller.state.control.paused || controller.state.showsVideoRemoval
                || StorageNotes.isRemovingVideo(in: dataDirectory)
        {
            refreshSourceLines(ifOlderThan: .seconds(4))
        }
        meetings.refresh()
        if contextRange.enabled { contextRange.refreshAvailability() }
        do {
            try controller.resumeIfTimedPauseEnded()
        } catch {
            logger.error("timed resume failed: \(String(describing: error), privacy: .public)")
        }
        if context == nil {
            controller.retryStartupIfDue(startupRecovery) { start(automatic: true) }
        }
        if context == nil || controller.state.shownQuietStop != nil {
            statusWriter.refreshStartupIfDue(controller.state)
        }
        followGoogleDriveSwitch()
        runRetentionIfDue()
        forgetOnGoogleDriveIfDue()
        runFullBackupIfDue()
        checkRunningBackupIfDue()
        sendDeletionsIfDue()
        copyRecordingsIfDue()
        scrubFreePagesIfDue()
        finishPendingPurge()
        readTodayIfDue()
        noteTimeAway()
        checkForUpdate()
        checkLocalUpdate()
        appUpdater.tick()
        reopenMeetingNotes()
    }

    func updateAppHides() {
        if !controller.state.settingsAreLost { keepSettingsMark() }
        _ = appHideClock
        guard !SettingsFileMark.settingsAreLost(in: dataDirectory) else { return }
        do {
            try appHideClock.check(dataDirectory: dataDirectory)
        } catch {
            logger.error("could not update timed app hides")
        }
    }

    static let awayAfter: TimeInterval = 300

    private func noteTimeAway(now: Date = Date()) {
        let idle = ScreenTextSource.secondsSinceLastInput()
        let lastInput = now.addingTimeInterval(-idle)
        if idle >= Self.awayAfter {
            if awaySince == nil { awaySince = lastInput }
            return
        }
        guard let since = awaySince else { return }
        awaySince = nil
        guard let moments = context?.database.moments else { return }
        let logger = logger
        Task.detached(priority: .utility) {
            do {
                try moments.recordAway(from: since, to: lastInput)
            } catch {
                logger.error("time away: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func readTodayIfDue(now: Date = Date()) {
        guard !isReadingToday, let moments = context?.database.moments else { return }
        if let last = todayReadAt, now.timeIntervalSince(last) < 60 { return }
        todayReadAt = now
        isReadingToday = true
        Task {
            defer { isReadingToday = false }
            let read = Task.detached(priority: .utility) {
                try TodaySummary.read(from: moments)
            }
            guard
                let today = try? await read.value,
                context?.database.moments === moments,
                today != controller.state.today
            else { return }
            controller.update { $0.today = today }
        }
    }

    func latestSeen(now: Date = Date()) async -> String? {
        guard let moments = context?.database.moments else { return nil }
        let newest = try? await Task.detached(priority: .utility) {
            try moments.newestMoments(since: now.addingTimeInterval(-60), limit: 5)
        }.value
        let own = Bundle.main.bundleIdentifier
        guard
            let seen = newest?.first(where: { $0.bundleID != own && !$0.appName.isEmpty })
        else { return nil }
        return seen.windowTitle.isEmpty ? seen.appName : "\(seen.appName): \(seen.windowTitle)"
    }

    private func finishPendingPurge() {
        guard let database = context?.database, database.hasPendingPurge else { return }
        let hold = appUpdater.hold(.recording)
        Task {
            do {
                _ = try await Task.detached(priority: .utility) {
                    try database.finishPendingPurge()
                }.value
            } catch {
                logger.error("pending purge could not finish, will retry")
            }
            hold.release()
            appUpdater.tick()
        }
    }

    private func scrubFreePagesIfDue() {
        guard isFreePageScrubDue, let database = context?.database else { return }
        isFreePageScrubDue = false
        isScrubbingFreePages = true
        let hold = appUpdater.hold(.recording)
        let log = logger
        Task.detached(priority: .utility) { [weak self] in
            do {
                var result = try database.scrubFreePagesOnceIfDue()
                for _ in 0..<10 where result == .waitingForReaders {
                    try await Task.sleep(for: .seconds(30))
                    result = try database.scrubFreePagesOnceIfDue(rewritten: true)
                }
                log.log("free page scrub: \(String(describing: result), privacy: .public)")
            } catch {
                let reason = String(describing: error)
                log.error("free page scrub failed: \(reason, privacy: .public)")
            }
            await hold.release()
            await self?.freePageScrubEnded()
        }
    }

    private func freePageScrubEnded() {
        isScrubbingFreePages = false
    }

    private func stopIfDatabaseIsGone() {
        guard let watch = databaseWatch, !watch.isStillThere() else { return }
        interruptMeetings(forget: true)
        databaseWatch = nil
        logger.error("recall.db was deleted or replaced: stopping every source")
        queueLifecycle {
            await $0.discardBuffered()
            await $0.stop()
        }
        lifecycleCoordinator.forgetSources()
        searchPanel.dismiss()
        panelSearch = nil
        remoteAccess.unconfigure()
        stopScreenImages()
        context = nil
        quietWatch.use(limits: .init(), pictures: nil)
        todayReadAt = nil
        controller.update { $0.markDatabaseLost() }
    }
}
