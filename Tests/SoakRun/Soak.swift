import Foundation
import RecallCore
import RecallEmbeddings
import RecallServer

@testable import RecallAudio
@testable import RecallKit
@testable import RecallScreen
@testable import RecallStorage

@MainActor
final class Soak {
    let folder: URL
    let day: Day
    let end: Date
    let profile: String
    let database: RecallDatabase
    let context: CaptureContext
    let control: RecordingControl
    let gate: AwayGate
    let pause: SavedPause
    private var sleepWatch: (any DispatchSourceTimer)?
    private var startedAt = Date()
    let mac = FakeMac()
    let text: TextFeed
    let screen: ScreenFeed
    let mic: SoundFeed
    let system: SoundFeed
    let transcription: TranscriptionPipeline
    let engine: any EmbeddingEngine
    let worker: WorkerEmbeddingEngine?
    let recorder: FrameRecorder
    let audio: AudioRecorder
    let sources: LiveSources
    let coordinator: LifecycleCoordinator
    var audit: Audit
    var phase = Phase.busy
    var lines: [String] = []
    var missedTitles = 0
    var checkedTitles = 0
    var stuckMinutes = 0
    var cleaning = false
    var peak = PeakWatch()
    let ledger: Ledger
    var quitAsked = false
    let born = Date()
    private var quitSignal: (any DispatchSourceSignal)?

    init(work: URL, port: Int, day: Day, end: Date, profile: String) throws {
        folder = work.appendingPathComponent("data")
        self.day = day
        self.end = end
        self.profile = profile
        ledger = Ledger(work)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let keys = FileKeys(work)
        let config = RecallConfig(
            dataDirectory: folder,
            transcriptionTier: profile == "small" ? .heavy : .light,
            visualRecord: VisualRecordSettings(enabled: profile != "novideo"),
            server: ServerSettings(enabled: true, port: port)
        )
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        context = CaptureContext(
            config: config, hardware: profile == "small" ? .heavy : .light, database: database,
            mediaFiles: LazyMediaFiles(dataDirectory: folder, keyStore: keys)
        )
        control = RecordingControl(dataDirectory: folder)
        let early = EarlyStop { day.now().phase == .locked }
        let gate = AwayGate(early: early)
        self.gate = gate
        try control.write(RecordingState())
        let pause = SavedPause(control: control)
        self.pause = pause
        let voices = (try? FileManager.default.contentsOfDirectory(at: work.appendingPathComponent("voice"), includingPropertiesForKeys: nil)) ?? []
        let voice = try voices.sorted { $0.path < $1.path }.filter { $0.pathExtension == "wav" }
            .flatMap { try AudioFileReader.samples(from: $0) + [Float](repeating: 0, count: 8_000) }
        say("voice seconds \(voice.count / 16_000)")
        text = TextFeed(day: day, firstSerial: Int(Date().timeIntervalSince1970 / 150) % 1_000_000, ledger: ledger)
        screen = ScreenFeed(day: day, ledger: ledger)
        let offset = (Int(ProcessInfo.processInfo.environment["SOAK_OFFSET"] ?? "") ?? 0) * 171_717
        say("offset \(offset)")
        mic = SoundFeed(day: day, stream: "mic", voice: voice, offset: offset, ledger: ledger)
        system = SoundFeed(day: day, stream: "system", voice: voice, offset: voice.count / 2 + offset, ledger: ledger)

        let scripted = profile == "scripted" || profile == "nospeech"
        transcription = scripted
            ? TranscriptionPipeline(
                engine: ScriptedEngine(tier: .light), makeDiarizer: { _ in nil }, database: database,
                storedAudio: EncryptedAudioReader(mediaFiles: context.mediaFiles))
            : TranscriptionPipeline(context: context)
        let meaning = MeaningSetup(tier: context.tier)
        worker = scripted || profile == "big" ? nil : meaning.engine() as? WorkerEmbeddingEngine
        engine = worker ?? HashEngine()
        say("engines: speech \(scripted ? "scripted" : "real"), meaning \(worker == nil ? "hash" : "real"), tier \(context.tier.rawValue)")

        let away: @Sendable () -> Bool = { gate.isAway || early.isClosed }
        let pipeline = CapturePipeline(
            provider: text, store: database.moments, exclusions: config.exclusions,
            ocr: ["novideo", "noocr"].contains(profile) ? nil : OCRFallback(pixels: screen), shortestUpdateGap: 30
        )
        let screenText = ScreenTextSource(
            pipeline: pipeline, interval: config.captureInterval, isTrusted: { true }, isAway: away,
            isPaused: { pause.isPaused }, changes: pause.changes,
            secondsSinceInput: {
                let at = day.now()
                return [.busy, .meeting].contains(at.phase) ? 0 : at.since
            }
        )
        let saved = control
        let speech = transcription
        audio = AudioRecorder(
            context: context, chunkHandler: speech, inputs: [.mic: mic, .system: system],
            options: AudioRecorderOptions(), watchesSleep: false,
            speechCheck: scripted ? nil : SileroSpeechCheck(), isAway: { gate.audioCheck() || pause.isPaused },
            refuses: { early.refuses($0) }, isMicrophoneOff: { pause.isMicrophoneOff },
            savedControl: { saved.currentOrPaused() }
        )
        recorder = FrameRecorder(
            context: context, source: screen, frontWindow: NoFrontWindowCheck(),
            segmentDuration: FrameRecorder.defaultSegmentDuration, now: { Date() }, makeEncoder: nil,
            displaysAwake: { true }, isAway: { away() || pause.isPaused }, recentFrames: RecentFrames(),
            liveCoverage: CaptureCoverage(), savedControl: { saved.currentOrPaused() }
        )
        let status = TranscriptionStatusSource(
            work: { await speech.statusLine() },
            skipped: { await speech.skippedSegments() },
            database: database, now: { Date() }
        )
        let search = ServiceSearch(
            database: database, engine: engine,
            isReady: { [profile] in scripted || profile == "big" || meaning.folder.isDownloaded(meaning.model) }
        )
        sources = LiveSources(sources: [
            AwayAwareSource(wrapping: screenText, gate: gate),
            AwayAwareSource(wrapping: audio, gate: gate),
            AwayAwareSource(wrapping: recorder, gate: gate),
            status,
            LocalServer(context: context, control: control, searcher: search),
            AwayStoppingSource(
                wrapping: EmbeddingIndexer(database: database, engine: engine, battery: .never), gate: gate
            ),
        ])
        pause.onPause { [weak sources] state in Task { await sources?.pauseSeen(state) } }
        coordinator = LifecycleCoordinator(
            gate: gate, control: control, lockCheckStore: MemoryLockStore(), builds: MacOSBuild()
        )
        if profile == "big", try database.moments.count() == 0 { try Self.fill(database) }
        audit = Audit(database)
        try audit.look()
        say("already there: moments \(audit.moments) frames \(audit.frames) clips \(audit.clips) schema \(try database.schemaVersion())")
        audit.moments = 0
        audit.frames = 0
        audit.videos = 0
        audit.videoBytes = 0
        audit.clips = 0
        audit.clipBytes = 0
        audit.micSeconds = 0
        audit.systemSeconds = 0
        audit.transcripts = 0
    }

    static func fill(_ database: RecallDatabase) throws {
        let begin = Date()
        let first = begin.addingTimeInterval(-80 * 86_400)
        let step = 80.0 * 86_400 / 100_000
        for part in 0..<200 {
            try autoreleasepool {
                var maker = ScreenMaker(Scene.allCases[part % Scene.allCases.count], serial: part)
                try database.inTransaction {
                    for index in 0..<500 {
                        let at = first.addingTimeInterval(Double(part * 500 + index) * step)
                        let shot = maker.next(at: at)
                        try database.moments.insert(
                            Moment(
                                timestamp: at, appName: shot.appName, bundleID: shot.bundleID,
                                windowTitle: "Old \(shot.windowTitle) \(index / 10)", url: shot.url,
                                text: String(shot.text.prefix(2_500)), source: .accessibility
                            )
                        )
                        if index % 10 < 3 {
                            try database.transcripts.insert(
                                TranscriptRecord(
                                    stream: .mic, startedAt: at, endedAt: at.addingTimeInterval(8),
                                    speaker: "You", text: maker.sentence(18)
                                )
                            )
                        }
                    }
                }
            }
            if part % 40 == 39 { say("NOTE filled \((part + 1) * 500) screens in \(f(Date().timeIntervalSince(begin))) s") }
        }
    }

    func run() async throws {
        let sweep = MediaSweep(database: database, mediaFolder: MediaFolder(dataDirectory: folder), mediaFiles: context.mediaFiles)
        DispatchQueue.global(qos: .utility).async { _ = try? sweep.run() }
        coordinator.attach(mac)
        coordinator.sources = sources
        startedAt = Date()
        ledger.note("edge", "start", at: startedAt)
        followSleep()
        coordinator.startSources()
        await coordinator.idle()
        listenForQuit()
        var second = 0
        var minute = 0
        var nextMinute = Date().addingTimeInterval(60)
        var nextClean = Date().addingTimeInterval(1_200 / day.scale)
        cleanUp()
        while Date() < end {
            if quitAsked { await quit() }
            let ahead = day.now()
            if ![.locked, .asleep].contains(ahead.phase) || ahead.since >= Double(2 - ahead.cycle % 3) { move(to: ahead.phase) }
            if second % 5 == 0 { await housekeeping() }
            if second % 60 == 7 { readToday() }
            if Date() >= nextMinute {
                minute += 1
                nextMinute = nextMinute.addingTimeInterval(60)
                try await measure(minute)
                if minute % 15 == 0 { await detail() }
            }
            if Date() >= nextClean {
                nextClean = Date().addingTimeInterval(1_200 / day.scale)
                cleanUp()
            }
            second += 1
            try? await Task.sleep(for: .seconds(1))
        }
        try await finish(minute)
    }

    private func listenForQuit() {
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.quitAsked = true } }
        source.resume()
        quitSignal = source
    }

    private func followSleep() {
        guard let early = gate.early else { return }
        sleepWatch = Self.sleepTimer(day: day, early: early, ledger: ledger, startedAt: startedAt)
    }

    private nonisolated static func sleepTimer(
        day: Day, early: EarlyStop, ledger: Ledger, startedAt: Date
    ) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "soak.sleep"))
        timer.schedule(deadline: .now(), repeating: 0.02)
        var told = false
        timer.setEventHandler {
            let now = day.now()
            guard now.phase == .asleep else {
                told = false
                return early.sleepEnded()
            }
            early.sleepBegan()
            guard !told else { return }
            told = true
            let late = min(day.now().since, Date().timeIntervalSince(startedAt))
            ledger.note("told", "asleep", value: late)
            if late > 0.1 { say("NOTE the sleep was told \(f(late, 2)) s late") }
        }
        timer.resume()
        return timer
    }

    private func begins(_ next: Phase) -> Date {
        guard [.locked, .asleep].contains(next) else { return Date() }
        return max(startedAt.addingTimeInterval(0.001), Date(timeIntervalSinceNow: -day.now().since))
    }

    private func quit() async -> Never {
        let now = day.now().phase
        if [.locked, .asleep].contains(now), now != phase {
            ledger.note("edge", "late-quit", at: begins(now))
        }
        ledger.note("edge", "quit")
        coordinator.detach()
        coordinator.stopSources()
        await coordinator.idle()
        if let left = coordinator.status.stillStopping, !left.isEmpty {
            say("STILL STOPPING \(left.joined(separator: ", "))")
            try? await Task.sleep(for: .seconds(90))
            exit(3)
        }
        say("QUIT")
        exit(0)
    }

    private func move(to next: Phase) {
        guard next != phase else { return }
        ledger.note("edge", next.rawValue, at: begins(next))
        switch phase {
        case .paused: _ = try? control.update { $0.paused = false }
        case .meeting: _ = try? control.update { $0.callMode = false }
        case .locked:
            mac.seen = .unlocked
            mac.send(.unlock)
        case .asleep:
            mac.seen = .unlocked
            mac.send(.wake)
        default: break
        }
        switch next {
        case .paused: _ = try? control.update { $0.paused = true }
        case .meeting: _ = try? control.update { $0.callMode = true }
        case .locked:
            mac.seen.screenLocked = true
            mac.send(.lock)
        case .asleep:
            mac.seen.displayAsleep = true
            let asked = Date()
            mac.send(.sleep, acknowledge: SleepAcknowledgement {
                let took = Date().timeIntervalSince(asked)
                if took > 5 { say("NOTE sleep took \(f(took)) s to be ready") }
            })
        default: break
        }
        phase = next
    }

    private func housekeeping() async {
        coordinator.reconcile()
        lines = await sources.statusLines()
        let status = AppStatus(
            pid: getpid(), version: "soak", accessibilityTrusted: true, state: .recording,
            writtenAt: Date(), sources: lines, lifecycle: coordinator.status
        )
        try? AppStatusFile.write(status, in: folder)
        if database.hasPendingPurge {
            let database = database
            Task.detached(priority: .utility) { _ = try? database.finishPendingPurge() }
        }
    }

    private func readToday() {
        let moments = database.moments
        Task.detached(priority: .utility) { _ = try? TodaySummary.read(from: moments) }
    }

    private func cleanUp() {
        guard !cleaning else {
            say("NOTE cleanup still running")
            return
        }
        cleaning = true
        var policy = context.retention
        if profile == "small" {
            policy.fitsFreeSpace = false
            policy.budgetBytes = 60_000_000
        }
        let job = RetentionJob(
            database: database, mediaFolder: MediaFolder(dataDirectory: folder), policy: policy,
            mediaFiles: context.mediaFiles
        )
        let start = Date()
        let pretend = profile == "small" ? start.addingTimeInterval(23 * 3_600) : start
        Task {
            let result = await Task.detached(priority: .utility) { Result { try job.run(now: pretend) } }.value
            cleaning = false
            switch result {
            case .success(let report):
                say("K cleanup \(f(Date().timeIntervalSince(start), 2)) s: \(report.summary)" + report.fileErrors.prefix(3).map { " ERROR \($0)" }.joined())
            case .failure(let error): say("K cleanup FAILED \(error)")
            }
        }
    }

    private func age(_ date: Date?) -> String { date.map { "\(Int(Date().timeIntervalSince($0)))" } ?? "-" }

    private func measure(_ minute: Int) async throws {
        let begin = Date()
        try audit.look()
        let newest = try audit.newest()
        let usage = Usage.of()
        let handles = Handles.now()
        let database = database
        let model = engine.modelID
        let (index, waiting, side, media) = try await Task.detached(priority: .utility) { [folder] in
            (
                try database.embeddings.counts(model: model),
                try database.transcripts.pendingAudioSegments(limit: 1_000).count,
                PendingMediaRows.count(in: MediaFolder(dataDirectory: folder)),
                folderBytes(folder.appendingPathComponent("media"))
            )
        }.value
        let counts = await recorder.frameCounts()
        let queued = await transcription.queuedCount()
        for title in text.takeFinished(before: Date().addingTimeInterval(-90)) where title.reads >= 5 {
            checkedTitles += 1
            if try !audit.has(title: title.title) {
                missedTitles += 1
                say("MISSED screen text \(title.title) read \(title.reads) times")
            }
        }
        let at = day.now()
        let lived = min(at.since, Date().timeIntervalSince(born))
        var stuck: [String] = []
        if [.busy, .meeting].contains(at.phase), lived > 240 {
            if newest.screen.map({ Date().timeIntervalSince($0) > 120 }) ?? true { stuck.append("text") }
            if newest.frame.map({ Date().timeIntervalSince($0) > 420 }) ?? true, lived > 420 { stuck.append("video") }
            if newest.sound.map({ Date().timeIntervalSince($0) > 180 }) ?? true { stuck.append("sound") }
            if newest.words.map({ Date().timeIntervalSince($0) > 420 }) ?? true, lived > 420 { stuck.append("words") }
        }
        if !stuck.isEmpty {
            stuckMinutes += 1
            say("STUCK \(stuck.joined(separator: ",")) minute \(minute)")
        }
        var line = "M \(minute) \(at.cycle)\(at.phase.rawValue) mb=\(f(usage.footprint)) pk=\(f(peak.take())) heap=\(f(mallocMB())) cpu=\(f(usage.cpu)) fd=\(handles.files)/\(handles.sockets)/\(handles.pipes)/\(handles.other) th=\(threadCount()) port=\(portCount())"
        if let pid = await worker?.workerProcessIdentifier {
            let child = Usage.of(pid)
            line += " wk=\(f(child.footprint)) wcpu=\(f(child.cpu))"
        }
        let base = folder.appendingPathComponent("recall.db")
        let temp = folderBytes(URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? folder.path))
        line += " db=\(f(fileMB(base), 2)) wal=\(f(fileMB(URL(fileURLWithPath: base.path + "-wal")), 2)) med=\(f(Double(media.bytes) / 1e6))/\(media.files) tmp=\(f(Double(temp.bytes) / 1e6))/\(temp.files) wr=\(f(usage.diskWrites, 0))"
        line += " wait=\(side)/\(waiting)/\(queued)/\(index.pendingMoments)/\(index.pendingTranscripts) bad=\(index.failedMoments + index.failedTranscripts)"
        line += " fr=\(screen.totalFed)/\(counts.seen)/\(counts.kept)/\(audit.frames) seg=\(audit.videos) txt=\(text.totalReads)/\(audit.moments)"
        line += " mic=\(Int(mic.talkedSeconds))/\(Int(audit.micSeconds)) sys=\(Int(system.talkedSeconds))/\(Int(audit.systemSeconds)) clip=\(audit.clips) words=\(audit.transcripts)"
        line += " age=\(age(newest.screen))/\(age(newest.frame))/\(age(newest.sound))/\(age(newest.words)) win=\(checkedTitles - missedTitles)/\(checkedTitles) look=\(f(Date().timeIntervalSince(begin), 2))"
        say(line)
    }

    private func detail() async {
        for line in lines where !line.isEmpty { say("S " + line.prefix(300)) }
        if let tables = try? audit.tables() { say("T " + tables) }
    }

    private func finish(_ minute: Int) async throws {
        try await measure(minute + 1)
        let kept = Usage.of().footprint
        let inUse = mallocMB()
        let freed = malloc_zone_pressure_relief(nil, 0)
        try await Task.sleep(for: .seconds(5))
        say("RELIEF footprint \(f(kept)) to \(f(Usage.of().footprint)) MB, heap in use \(f(inUse)) to \(f(mallocMB())) MB, malloc says \(f(Double(freed) / 1_048_576)) MB returned")
        try await measure(minute + 2)
        say("ending, sources stop")
        ledger.note("edge", "quit")
        let stopping = Date()
        coordinator.stopSources()
        await coordinator.idle()
        say("stopped in \(f(Date().timeIntervalSince(stopping))) s")
        if let left = coordinator.status.stillStopping, !left.isEmpty {
            say("STILL STOPPING \(left.joined(separator: ", "))")
            try? await Task.sleep(for: .seconds(90))
            exit(3)
        }
        await transcription.catchUp()
        await transcription.waitUntilIdle()
        try await Task.sleep(for: .seconds(20))
        await housekeeping()
        try await measure(minute + 3)
        await detail()
        let files = try audit.files(in: folder)
        say("FILES all \(files.all) without_row \(files.orphans) rows_without_file \(files.missing)")
        say("INTEGRITY \(try audit.text("PRAGMA quick_check")) moments \(try audit.text("SELECT count(*) FROM moments")) repeated_words \(try audit.text("SELECT count(*) - count(DISTINCT id) FROM transcript_segments"))")
        say("VIDEO longest_s \(try audit.text("SELECT max(ended_at - started_at) FROM video_segments")) AUDIO longest_s \(try audit.text("SELECT max(ended_at - started_at) FROM audio_segments"))")
        say("RESULT minutes \(minute) stuck_minutes \(stuckMinutes) windows_missed \(missedTitles) of \(checkedTitles)")
        say("SOAK END")
    }
}
