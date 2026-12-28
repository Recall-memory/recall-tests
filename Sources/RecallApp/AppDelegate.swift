import AppKit
import OSLog
import RecallCore
import RecallDrive
import RecallKit
import RecallScreen
import RecallServer
import RecallStorage

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let logger = Logger(subsystem: "io.github.harsha0912.recall", category: "capture")

    let dataDirectory = DataDirectory.resolve()
    lazy var controller = AppController(control: RecordingControl(dataDirectory: dataDirectory))
    lazy var statusWriter: AppStatusWriter = {
        let writer = AppStatusWriter(dataDirectory: dataDirectory, logger: logger)
        writer.willReplaceStatus = { [unowned self] in updateAppHides() }
        if localUpdates != nil {
            writer.updateReady = { [unowned self] in
                updateWorkIdle() && !controller.state.backupRemovalPending
                    && !controller.state.recordChoiceIsUnsaved
                    && !meetingNotes.blocksUpdates
            }
            writer.databaseSchema = { [unowned self] in context == nil ? nil : databaseSchema }
        }
        return writer
    }()
    lazy var statusItem = StatusItemController { [weak self] action in self?.handle(action) }
    lazy var remoteAccess: RemoteAccess = {
        let access = RemoteAccess(directory: dataDirectory)
        access.openPage = { [weak self] asked in
            self?.showSettings(.cloudApps, page: .remoteMCP, asked: asked)
        }
        return access
    }()
    let awayGate = AwayGate(early: EarlyStop { SessionWatcher.readsLocked() })
    lazy var quietWatch = makeQuietWatch()
    let chosenAppsWatch = ChosenAppsWatch()
    let hotKeys = GlobalHotKeys()
    let contextSharing = ClaudeSharing()
    lazy var aiApps = AIAppsWindow(dataDirectory: dataDirectory)
    let visualShareWindow = VisualShareWindow()
    var visualAIApps: (window: AIAppsWindow, access: VisualAccessModel)?
    lazy var visualSharing = VisualSharingService(
        make: screenImagesMaker(),
        away: { [awayGate] in awayGate.isAway },
        present: { [visualShareWindow] in visualShareWindow.present($0) },
        dismiss: { [visualShareWindow] in visualShareWindow.dismiss() }
    )
    lazy var contextRange = makeContextRangeController()
    lazy var pictureRange = PictureRange(
        source: { [weak self] in self?.visualSharing.ranges },
        switchedOnAt: { [dataDirectory] in
            ScreenImagesChoice(dataDirectory: dataDirectory).since
        },
        prepare: { [weak self] in await self?.savePictures(from: $0) }
    )
    lazy var meetings = makeMeetingController()
    let meetingPrompt = MeetingPrompt()
    let meetingNotes = MeetingNotesWindow()
    let searchPanel = SearchPanelController()
    let ownWindowScene = OwnWindowScene()
    let timelineFrames = TimelineFrameSaves()
    var panelSearch: PanelSearch?
    lazy var lifecycleCoordinator = LifecycleCoordinator(
        gate: awayGate,
        control: controller.control,
        lockCheckStore: FileLockCheckStore(dataDirectory: dataDirectory),
        builds: MacOSBuild()
    )
    lazy var sessionWatcher = SessionWatcher(early: awayGate.early)
    var context: CaptureContext?
    var sources: LiveSources? { lifecycleCoordinator.sources }
    var retention = CleanupTimer()
    lazy var cleanupDates = CleanupDates(dataDirectory: dataDirectory)
    var databaseWatch: DatabaseFileWatch?
    let brokenHistory = BrokenHistory()
    var startupRecovery: StartupRecovery?
    var settingsMarkFailed = false
    private(set) var isStarting = false
    private var startsAgain = false
    private(set) var isQuitting = false
    private(set) var isShuttingDown = false
    private var shutdown: Task<Void, Never>?
    let runningDeletions = RunningDeletions()
    private(set) lazy var waitingQuit = WaitingQuit(for: runningDeletions)
    var isRetentionRunning = false {
        didSet {
            backupRemovalCheck.historyChanged()
            noteCleaningUp()
        }
    }
    var isFreePageScrubDue = true
    var isScrubbingFreePages = false {
        didSet { noteCleaningUp() }
    }
    var googleDrive: (client: GoogleClient, session: DriveSession)?
    var googleSignIn: Task<Void, Never>?
    var googleBackUp = RetentionSchedule(interval: AppDelegate.googleBackUpInterval)
    var isGoogleBackUpRunning = false
    var isTurningOffGoogleDrive = false
    var fullBackupTries = AppDelegate.fullBackupSchedule
    var isFullBackupRunning = false
    var deletionTries = AppDelegate.deletionSchedule
    var isSendingDeletions = false
    var recordingsOnDrive: RecordingsCount?
    var recordingsRound = 0
    var recordingsMoved = false
    var recordingsRoundAt: Date?
    var couldNotCheckRecordings = false
    var isBackingUp = false
    var runningBackupChecks = AppDelegate.runningBackupSchedule
    var isRemovingOlderBackup = false
    var backupRemovals = 0
    var backupRefresh = 0
    var googleAccount: DriveAccount?
    var googleAccountTries = AppDelegate.recordingsSchedule
    var googleSignInPage: URL?
    var googleSignInNote: String?
    var signsInAgain = false
    var recordingsTries = AppDelegate.recordingsSchedule
    var isCopyingRecordings = false
    var unfinishedDeletes = 0 {
        didSet { backupRemovalCheck.historyChanged() }
    }
    var recordingsRoundEndedAt: Date?
    let welcomeResume = WelcomeResume()
    var restoreChoice: RestoreChoice {
        get { welcomeResume.choice }
        set { welcomeResume.choice = newValue }
    }
    let fullBackupWindow = FullBackupWindow()
    let secretClipboard = SecretClipboard()
    var todayReadAt: Date?
    var isReadingToday = false
    var backupCheckDue = Date.distantPast
    let backupRemovalCheck = BackupRemovalCheck()
    var databaseSchema: Int?
    lazy var updateSession = TrialUpdateSession.open(in: dataDirectory)
    lazy var localUpdates = LocalUpdateMonitor.enrolled(in: dataDirectory)
    lazy var appUpdater = AppUpdater.live()
    var awaySince: Date?
    private var controlObservation: RecordingObservation?
    private var requests = AppRequestInbox(alreadyThere: nil)
    private var updateRequestPoll: Timer?
    var handledUpdateStop: Date?
    var closesConnectionsOnQuit = false
    private var menuBarWatch = MenuBarItemWatch()
    private var housekeeping: Timer?
    lazy var appHideClock = AppHideClock.resuming(in: dataDirectory)
    private var lastSourceRefresh: ContinuousClock.Instant?
    private weak var pendingFallbackRefresh: LiveSources?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool)
        -> Bool
    {
        if OnboardingWindow.shared(for: dataDirectory).bringForwardIfVisible() { return false }
        handle(controller.state.reopenAction)
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        allowSessionsAfterQuit()
        watchControlFile()
        watchUpdateRequests()
        searchPanel.openSettings = { [weak self] in self?.handle(.openSettings) }
        searchPanel.openMenu = { [weak self] window in self?.statusItem.present(in: window) }
        saveFramesWhenTimelineOpens()
        wireRecentReplay()
        controller.onChange = { [weak self] state in self?.stateChanged(state) }
        controller.onSave = { [weak self] in self?.lifecycleCoordinator.controlChanged() }
        statusItem.show(controller.state)
        statusItem.onShownChange = { [weak self] _ in self?.noteMenuBarItem() }
        statusItem.meetingNeedsLock = { [weak self] in self?.meetingNeedsLock == true }
        statusItem.pictureRange = { [weak self] in self?.pictureRange.state ?? PictureRangeState() }

        let folder = dataDirectory.path
        let trusted = AccessibilityReader.isTrusted
        logger.log("launched, data folder \(folder, privacy: .public), trusted \(trusted)")
        statusWriter.write(controller.state)
        setUpGoogleDrive()
        restoreChoice = RestoreChoice(isWaiting: holdForRestoreChoice())
        if restoreChoice.isWaiting { HistoryBackup.clearLeftovers(in: dataDirectory) }
        showOnboardingIfNeeded(previous: statusWriter.previousRun)
        attachLifecycle()
        remoteAccess.endLeftover()
        startHousekeeping()
        if !restoreChoice.isWaiting { start() }
        wireAppUpdater()
        followAppUpdater()
        watchForOtherCopy()
    }

    private func showOnboardingIfNeeded(previous: AppStatus?) {
        let window = OnboardingWindow.shared(for: dataDirectory)
        window.onAction = { [weak self] action in self?.handle(action) }
        window.searchShortcut = { [weak self] in self?.controller.state.searchHotKey }
        window.latestSeen = { [weak self] in await self?.latestSeen() }
        window.menuBarItemShown = { [weak self] in self?.controller.state.menuBarItemShown }
        window.isSetupUnfinished = { [weak self] in
            self?.controller.state.isSetupUnfinished == true
        }
        welcomeResume.start = { [weak window] in window?.startAfterResuming() }
        window.restore =
            restoreChoice.isWaiting ? { [weak self] in self?.showRestore() } : nil
        window.onClosed = { [weak self] in
            if self?.restoreChoice.welcomeClosed() == true { self?.start() }
        }
        let opened = window.showIfNeeded(controller: controller, previous: previous)
        if !opened { _ = restoreChoice.welcomeClosed() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        waitingQuit.heard()
        reopenMeetingNotes(atOnce: true)
        if meetingNotes.refusesToQuit() {
            closesConnectionsOnQuit = false
            return .terminateCancel
        }
        let quit = QuitDuringDeletion(
            isDeleting: runningDeletions.isRunning,
            onlyScrubs: waitingQuit.onlyScrubs,
            isWaiting: waitingQuit.isWaiting,
            hasQuestionOpen: OpenProblems.inApp.count > 0,
            asksToQuitAnyway: DeleteDialogs.asksToQuitAnyway,
            wasToldToQuitAnyway: waitingQuit.isTold,
            isLogoutOrShutdown: DeleteDialogs.isLogoutOrShutdown(
                NSAppleEventManager.shared().currentAppleEvent
            )
        )
        switch quit.answer {
        case .quit:
            shutDown()
            return .terminateLater
        case .showQuestion:
            closesConnectionsOnQuit = false
            NSApp.modalWindow?.orderFrontRegardless()
        case .goOnDeleting:
            logger.log("quit: a delete goes on during a logout or shutdown")
        case .keepWaiting:
            NSApp.modalWindow?.orderFrontRegardless()
        case .waitForDeletion:
            quitAfterDeletion()
        }
        return .terminateCancel
    }

    private func quitAfterDeletion() {
        logger.log("quit: waiting for a delete to finish")
        waitingQuit.start(
            WaitingQuit.Steps(
                quitsAnyway: { [logger] problem, stays in
                    logger.log("quit: stayed open, a delete did not finish")
                    return await DeleteDialogs.quitsAnyway(after: problem, stays: stays)
                },
                soon: { work in RunLoopCall.soon { MainActor.assumeIsolated(work) } },
                afterMessage: { [logger] work in
                    let isMessage = RunLoopCall.afterMessage(work)
                    logger.log("quit: blocked, waits for a message: \(isMessage, privacy: .public)")
                    return isMessage
                },
                terminate: { NSApp.terminate(nil) },
                stayedOpen: { [weak self] in self?.closesConnectionsOnQuit = false }
            )
        )
    }

    private func shutDown() {
        isQuitting = true
        isShuttingDown = true
        waitingQuit.shutdownStarted()
        DeleteDialogs.question?.orderOut(nil)
        PermissionGuide.shared.close()
        appUpdater.isQuitting = true
        let closing = remoteAccess.shutdown()
        meetings.shutdown()
        meetingPrompt.dismiss()
        meetingNotes.forget()
        secretClipboard.clear()
        contextRange.shutdown()
        housekeeping?.invalidate()
        updateRequestPoll?.invalidate()
        if closesConnectionsOnQuit { askSessionsToClose() }
        visualSharing.quit()
        lifecycleCoordinator.detach()
        controlObservation?.cancel()
        if sources != nil { lifecycleCoordinator.stopSources() }
        let coordinator = lifecycleCoordinator
        shutdown = Task {
            await coordinator.idle()
            let stopped = await closing.value
            NSApp.reply(toApplicationShouldTerminate: stopped)
            if !stopped {
                isShuttingDown = false
                waitingQuit.shutdownFailed()
                DeleteDialogs.question?.orderFrontRegardless()
                appUpdater.isQuitting = false
                controller.update {
                    $0.quitCleanupPending = true
                    $0.sourceLines = []
                }
                startHousekeeping()
                remoteAccess.quitFailed()
            }
        }
    }

    func staysOpen() async -> Bool {
        if isShuttingDown { await shutdown?.value }
        return !isShuttingDown
    }

    func start(automatic: Bool = false) {
        guard !restoreChoice.holdsStart else { return }
        guard !isStarting else {
            startsAgain = startsAgain || !automatic
            return
        }
        isStarting = true
        let directory = dataDirectory
        var recovery =
            (automatic ? startupRecovery : nil) ?? StartupRecovery(dataDirectory: directory)
        recovery.willTry()
        keepSettingsMark()
        cleanupDates.launched()
        try? RecordChoiceFile.finish(in: directory)
        Task {
            defer { finishStart() }
            await Task.detached {
                HistoryBackup.clearLeftovers(in: directory)
            }.value
            do {
                let config = try ConfigFile.load(dataDirectory: directory)
                if !automatic { registerHotKeys(config.hotKeys) }
                show(config)
                var context = try await openContext(
                    config: config,
                    reopening: automatic ? recovery : nil
                )
                guard !isQuitting else { return }
                try OnboardingRecord.checkCaptureStart(in: directory)
                try ConfigFile.useSaved(in: &context)
                show(context.config)
                let live = try makeSources(context: context)
                databaseSchema = try? context.database.schemaVersion()
                self.context = context
                todayReadAt = nil
                lifecycleCoordinator.visualRecordAllowed = context.visualRecord.enabled
                lifecycleCoordinator.sources = live
                databaseWatch = DatabaseFileWatch(dataDirectory: directory)
                let pending = (try? context.database.hasPendingBackupRemoval()) != false
                let hasEverSaved = try? context.database.hasEverSaved()
                controller.update {
                    $0.isDatabaseOpen = true
                    $0.openFailure = nil
                    $0.initialPauseUnconfirmed = false
                    $0.backupRemovalPending = pending
                    $0.hasEverSaved = hasEverSaved
                    $0.learnEarlierHistory(nil)
                }
                startupRecovery = nil
                signOutAfterAnUnfinishedSetup()
                findEarlierRecordings()
                lifecycleCoordinator.startSources()
                logger.log("started \(live.sources.count, privacy: .public) sources")
                applyScreenImages(Self.launchChoice(ScreenImagesChoice(dataDirectory: directory)))
                if let watch = databaseWatch {
                    let database = context.database.hiding(context.config.claudeHidden)
                    let mediaFiles = context.mediaFiles
                    let exclusions = context.exclusions
                    remoteAccess.configure(queries: { [control = controller.control] in
                        RecallQueries(
                            database: database,
                            searcher: ServiceSearch.installed(
                                database: database,
                                dataDirectory: directory
                            ),
                            control: control,
                            dataDirectory: directory,
                            mediaFiles: mediaFiles,
                            exclusions: exclusions
                        )
                    }) {
                        [awayGate, control = controller.control] in
                        !awayGate.isAway && awayGate.audioEpoch != nil
                            && RemoteAccess.confirmed(in: directory) && watch.isStillThere()
                            && !control.currentOrPaused().paused
                            && RecallSessions.activeStop(in: directory) == nil
                    }
                }
                runRetentionIfDue()
            } catch {
                recovery.failed(error)
                startupRecovery = recovery
                controller.update {
                    $0.openFailure = "\(error)"
                    $0.initialPauseUnconfirmed = error is InitialCaptureError
                }
                logger.error("open failed: \(String(describing: error), privacy: .public)")
                if !automatic { askAboutLostSettings() }
            }
            Task { await refreshFullBackup() }
        }
    }

    private func show(_ config: RecallConfig) {
        controller.forgetUnusedRecordChoice()
        controller.update {
            $0.isServerEnabled = config.server.isEnabled
            $0.recordsPrivateWindows = config.exclusions.recordsPrivateWindows
            $0.recordChoice = RecordChoiceFile.read(in: dataDirectory)
            $0.videoIsAllowed = config.visualRecord.enabled != false
        }
    }

    private func finishStart() {
        isStarting = false
        guard startsAgain else { return }
        startsAgain = false
        guard !isQuitting else { return }
        controller.retryStartup(after: startupRecovery) { start() }
    }

    private func openContext(
        config: RecallConfig,
        reopening: StartupRecovery?
    ) async throws -> CaptureContext {
        let upgrade = DatabaseUpgrade(progress: { [weak self] step in
            Task { @MainActor in
                guard let self, self.isStarting else { return }
                self.controller.update {
                    $0.upgrade = step
                    $0.openFailure = nil
                }
            }
        })
        let retry = reopening == nil ? StartupRetry() : StartupRetry(delays: [])
        let context = try await retry.run(
            interactive: reopening == nil,
            onRetry: { [weak self] attempt, delay, error in
                await self?.startupWaits(attempt: attempt, delay: delay, error: error)
            },
            onGiveUp: { [weak self] _ in
                await self?.lifecycleCoordinator.setNote(nil)
            },
            { interactive in
                try await Task.detached {
                    try CaptureContext.live(
                        config: config,
                        interactive: interactive,
                        reopening: reopening,
                        upgrade: upgrade
                    )
                }.value
            }
        )
        lifecycleCoordinator.setNote(nil)
        return context
    }

    private func startupWaits(attempt: Int, delay: TimeInterval, error: any Error) {
        let note =
            "the Keychain is not ready yet (\(error)), try \(attempt) of "
            + "\(StartupRetry().delays.count), trying again in \(Int(delay)) s"
        logger.log("\(note, privacy: .public)")
        lifecycleCoordinator.setNote(note)
    }

    func queueLifecycle(_ work: @escaping @Sendable (LiveSources) async -> Void) {
        lifecycleCoordinator.enqueue(work)
    }

    func handle(_ report: ScreenTextSource.Report) {
        if case .failed(let failure) = report {
            logger.error("capture failed: \(failure, privacy: .public)")
        }
        if case .captured(let outcome, let total) = report {
            statusWriter.captured(at: Date())
            switch outcome {
            case .saved, .updated: statusWriter.saved(at: Date())
            default: break
            }
            logger.log(
                "capture: \(outcome.logLabel, privacy: .public), total \(total, privacy: .public)"
            )
        }
        controller.show(report)
        refreshSourceLines()
    }

    func refreshSourceLines(ifOlderThan minimum: Duration = .zero) {
        guard let sources else { return }
        let now = ContinuousClock.now
        if let lastSourceRefresh, now - lastSourceRefresh < minimum { return }
        let fallback = minimum > .zero
        if fallback {
            guard pendingFallbackRefresh !== sources else { return }
            pendingFallbackRefresh = sources
        }
        quietWatch.ask({ await sources.statusLines() }) { [weak self] lines in
            guard let self else { return }
            if fallback, pendingFallbackRefresh === sources { pendingFallbackRefresh = nil }
            guard self.sources === sources else { return }
            if let lastSourceRefresh, lastSourceRefresh > now { return }
            lastSourceRefresh = now
            lifecycleCoordinator.sourceLinesRead(lines, from: sources)
            let isHeld = context?.exclusions.isChanging == true
            let isPartial = chosenAppsWatch.current()
            if lines != controller.state.sourceLines || isHeld != controller.state.screenIsHeld
                || isPartial != controller.state.readsOnlyChosenApps
            {
                controller.update {
                    $0.sourceLines = lines
                    $0.screenIsHeld = isHeld
                    $0.readsOnlyChosenApps = isPartial
                }
            }
        }
    }

    func updateRemoteAccess(_ state: MenuState, asleep: Bool? = nil) {
        remoteAccess.update(
            suspended: state.control.paused || state.isAway || (asleep ?? state.isAsleep)
                || awayGate.isAway
                || !state.isDatabaseOpen || state.openFailure != nil
                || !lifecycleCoordinator.confirmedSession,
            images: state.screenImages == .on
        )
    }

    private func stateChanged(_ state: MenuState) {
        welcomeResume.stateChanged(state)
        ownWindowScene.follow(state.control)
        quietWatch.expect(state.expectedWork)
        updateRemoteAccess(state)
        meetings.refresh()
        if contextRange.enabled { contextRange.refreshAvailability() }
        if awayGate.isAway || state.isAway || state.isAsleep {
            interruptMeetings()
            statusItem.cancelMenu()
        }
        searchPanel.update(state, away: awayGate.isAway, search: panelSearch)
        statusItem.show(state)
        statusWriter.write(state)
    }

    private func watchControlFile() {
        let observation = controller.control.observe { [weak self] state in
            Task { @MainActor in
                self?.logger.log(
                    "control.json changed: paused \(state.paused), call mode \(state.callMode)"
                )
                self?.meetingNotes.forgetDeleted()
                self?.controller.controlChanged(state)
                self?.lifecycleCoordinator.controlChanged()
                self?.followSimulation(state)
                self?.followRequest(state)
                self?.followUpdateStop(state)
                self?.refreshSourceLines()
            }
        }
        controlObservation = observation
        requests = AppRequestInbox(alreadyThere: observation.initial.request)
        handledUpdateStop = observation.initial.updateStop?.requestedAt
        controller.follow(observation)
    }

    private func followRequest(_ state: RecordingState) {
        guard
            let request = requests.take(state.request, now: Date(), launch: UpdateLaunchID.current)
        else { return }
        logger.log("request from the recall command: \(request.kind.rawValue, privacy: .public)")
        switch request.kind {
        case .serverOn: setLocalServer(enabled: true)
        case .serverOff: setLocalServer(enabled: false)
        case .quit:
            reopenMeetingNotes(atOnce: true)
            if meetingNotes.refusesToQuit() {
                statusWriter.quitRefusedAt = request.requestedAt
                statusWriter.write(controller.state)
            } else {
                RunLoopCall.soon { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            }
        }
    }

    private func watchUpdateRequests() {
        guard
            let desk = UpdateNowDesk.open(
                in: dataDirectory,
                launch: UpdateLaunchID.current,
                for: appUpdater
            )
        else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                guard appUpdater.isAvailable else {
                    updateRequestPoll?.invalidate()
                    updateRequestPoll = nil
                    return
                }
                let taken = desk.poll(updater: appUpdater)
                for request in taken.fresh {
                    logger.log(
                        "update request from the recall command: \(request.action.rawValue, privacy: .public)"
                    )
                }
                if !taken.expired.isEmpty {
                    logger.log("refused \(taken.expired.count) late update requests")
                }
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        updateRequestPoll = timer
    }

    func noteMenuBarItem() {
        statusItem.watchWhetherShown()
        let now = ProcessInfo.processInfo.systemUptime
        guard let shown = menuBarWatch.saw(shown: statusItem.isShown, at: now) else { return }
        logger.log("menu bar icon \(shown ? "is showing" : "is not showing")")
        controller.update { $0.menuBarItemShown = shown }
    }

    private func startHousekeeping() {
        let timer = Timer(timeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                guard controller.state.quitCleanupPending else {
                    doHousekeeping()
                    return
                }
                statusWriter.write(controller.state)
                if let state = try? controller.control.read(), state.request?.kind == .quit {
                    followRequest(state)
                }
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        housekeeping = timer
    }
}
