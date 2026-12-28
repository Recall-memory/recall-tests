import AppKit
import Observation
import RecallAudio
import RecallKit
import RecallScreen
import RecallStorage

@MainActor @Observable
final class TimelinePlayerModel {
    typealias MakeSound = @MainActor (Data) throws -> any TimelineSound
    typealias Tick = @MainActor () async throws -> TimeInterval

    enum Sound: Equatable {
        case muted
        case asking
        case on
    }

    struct HeldFrame {
        let image: NSImage
        let frame: TimelineFrame
        var time: Date { frame.record.capturedAt }
    }

    enum Stage: Equatable {
        case shown
        case loading
        case failed
        case saving
        case missing
        case speechOnly
        case checking
        case paused
        case screenOff
        case screenFailed
        case withheld
    }

    private(set) var evidence: TimelineEvidence? {
        didSet { recheckHeld() }
    }
    private(set) var loading = true
    private(set) var message: String?
    private(set) var offset: TimeInterval = 0
    private(set) var playing = false
    private(set) var preparing = false
    private(set) var frame: TimelineFrame?
    private(set) var image: NSImage?
    private(set) var frameLoading = false
    private(set) var held: HeldFrame?
    private(set) var frameMessage: String?
    private(set) var localPicture: LocalPicture?
    private(set) var localStatus: LocalPlayStatus?
    private(set) var localDisplays: Set<UInt32> = []
    private(set) var silent: Set<TimelineSource> = []
    private(set) var unreached: Set<TimelineSource> = []
    private(set) var sound = Sound.muted
    private var soundSelection: SoundRequest?
    var soundPlan: SoundPlan? { soundSelection?.plan }
    var pendingSound: SoundRequest? { sound == .asking ? soundSelection : nil }
    @ObservationIgnored var opening: TimelineOpening?
    @ObservationIgnored var soundControlFocused = false {
        didSet { if soundControlFocused != oldValue { opening?.cancel() } }
    }
    @ObservationIgnored var backControlFocused = false {
        didSet { if backControlFocused != oldValue { opening?.cancel() } }
    }
    @ObservationIgnored var expandControlFocused = false {
        didSet { if expandControlFocused != oldValue { opening?.cancel() } }
    }
    var audio: @MainActor () -> AudioCapture = { .unknown }
    private(set) var recent: RecentReplay?
    var around: SearchItem?
    private(set) var window: RecentReplayWindow?
    var isFindingNeighbors: Bool { around != nil && loading }
    var neighborhood: [SearchItem]? { around == nil || loading ? nil : items }
    var expanded = false
    var requestSave: (@MainActor (ClosedRange<Date>) -> Void)?
    var beforeLocalLookup: @MainActor () async -> Void = {}
    @ObservationIgnored var beforeDecode: @MainActor () async -> Void = {}
    @ObservationIgnored private var heldTask: Task<Void, Never>?
    private static let heldCheck = Duration.milliseconds(250)
    var capture: (@MainActor () -> RecentCapture?)?
    private(set) var staleSince: Date?

    private let makeSound: MakeSound
    private let gate: PreviewAudioGate
    private let tick: Tick
    private let refreshDelay: Duration
    private let watchWindow: (hold: Duration, settle: Duration)
    private let speechBackoff: Duration
    private let cleanupDelay: Duration
    private let now: @MainActor () -> Date
    private var items: [SearchItem] = []
    private var context: CaptureContext?
    private var offloaded: OffloadedMedia?
    private var canAccess: @MainActor () -> Bool = { false }
    private var loadID = UUID()
    private var imageID = UUID()
    private var reader = MomentMovieReader()
    private var localScreen = LocalPlayScreen()
    private var localPending: (time: Date, displays: Set<UInt32>, preferred: UInt32?)?
    private var localInWindow = false
    private var localAsked: Date?
    private var frameTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var speechStamps: [Int: FrameStamp] = [:]
    private var probes: [Int: Int] = [:]
    private var reloading = false
    private var awaitsPicture = false
    private var sounds: (stretch: Int, ready: [TimelineSource: any TimelineSound])?
    private var leases: [TimelineSource: PreviewAudioGate.Playback] = [:]
    private var soundID = UUID()
    @ObservationIgnored private var replayCovered = false
    private var liveTask: Task<Void, Never>?
    private var fetched: (items: [SearchItem], from: Date, through: Date, full: Date)?
    private var asked: ClosedRange<Date>?
    private var refreshes = 0
    private var applied = 0
    private var soundStale = false

    init(
        makeSound: @escaping MakeSound = { try RecordedSound(clip: $0) },
        gate: PreviewAudioGate = .shared,
        tick: @escaping Tick = {
            let clock = ContinuousClock()
            let start = clock.now
            try await Task.sleep(for: .milliseconds(50))
            let passed = (clock.now - start).components
            return TimeInterval(passed.seconds) + TimeInterval(passed.attoseconds) / 1e18
        },
        refreshDelay: Duration = .milliseconds(500),
        watchWindow: (hold: Duration, settle: Duration) = (.seconds(2), .seconds(10)),
        speechBackoff: Duration = .seconds(5),
        cleanupDelay: Duration = .seconds(2),
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.makeSound = makeSound
        self.gate = gate
        self.tick = tick
        self.refreshDelay = refreshDelay
        self.watchWindow = watchWindow
        self.speechBackoff = speechBackoff
        self.cleanupDelay = cleanupDelay
        self.now = now
    }

    var canShow: Bool { evidence != nil && message == nil && canAccess() }

    var audible: Bool { !leases.isEmpty }

    var hasSpeech: Bool { evidence?.speech.isEmpty == false }

    var notice: String? {
        guard !loading else { return nil }
        if let message { return message }
        return canShow ? nil : OpeningProblem.noTimeline
    }

    var place: TimelinePlace? { evidence?.selection.place(at: offset) }

    var currentLine: TimelineSource? {
        guard let evidence, let place else { return nil }
        return evidence.line(at: place)
    }

    var frameStage: Stage {
        if image != nil, frame != nil || localPicture != nil { return .shown }
        if frameLoading { return .loading }
        if frameMessage != nil { return .failed }
        if localStatus != nil { return .withheld }
        if recent != nil { return recentStage }
        guard let evidence, let place, evidence.showsScreen(in: place.stretch) else {
            return .speechOnly
        }
        return evidence.saving.contains(place.stretch) ? .saving : .missing
    }

    var canCheckAgain: Bool { recent == nil && frameStage == .missing }

    var frameAccessibilityLabel: String? {
        guard canShow, image != nil else { return nil }
        if let frame {
            let time = frame.record.capturedAt.formatted(date: .abbreviated, time: .standard)
            return "Screen frame saved at \(time)"
        }
        guard let localPicture else { return nil }
        let time = localPicture.capturedAt.formatted(date: .abbreviated, time: .standard)
        let whole = Int(localAge ?? 0)
        guard whole >= 1 else { return "Local-only screen frame saved at \(time)" }
        let unit = whole == 1 ? "second" : "seconds"
        return "Local-only screen frame saved at \(time), \(whole) \(unit) before this point"
    }

    var localAge: TimeInterval? {
        guard image != nil, frame == nil, let localPicture, let time = localTime else { return nil }
        return localPicture.age(at: time)
    }

    private var localTime: Date? { isLive ? clock : place?.time }

    func load(
        items: [SearchItem],
        context: CaptureContext,
        offloaded: OffloadedMedia? = nil,
        canAccess: @escaping @MainActor () -> Bool = { true }
    ) async {
        guard !Task.isCancelled, canAccess() else {
            opening = nil
            return
        }
        if recent != nil {
            await loadRecent(context: context, offloaded: offloaded, canAccess: canAccess)
            return
        }
        if self.context != nil || opening?.matches(items) != true { opening = nil }
        reset()
        self.canAccess = canAccess
        self.items = items
        self.context = context
        self.offloaded = offloaded
        let token = UUID()
        loadID = token
        defer {
            if token == loadID {
                opening = nil
                if Task.isCancelled || !canAccess() { stop() }
            }
        }
        loading = true
        message = nil
        do {
            var items = items
            if let around {
                items = try await TimelineEvidence.surroundings(of: around, context: context)
                guard !Task.isCancelled, token == loadID, canAccess() else { return }
                self.items = items
            }
            var loaded = try await TimelineEvidence.load(items: items, context: context)
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            let local = await findLocal(in: loaded, window: nil, context: context)
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            loaded.saving = TimelineEvidence.recent(loaded.selection, now: now())
            localDisplays = local
            evidence = loaded
            silent = Self.silent(in: loaded)
            unreached = []
            if opening?.shouldAdvance == true { offset = min(1, loaded.selection.length) }
            if let source = around.flatMap(TimelinePeriod.init)?.source,
                let start = loaded.selection.offset(of: source)
            {
                offset = start
            }
            waitForPicture()
            loading = false
            showFrame()
            watchForFrames(token: token)
            watchSpeech(token: token)
            watchCleanup(token: token)
        } catch {
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            fail()
        }
    }

    func seek(to value: TimeInterval) {
        guard allowed(), let evidence else { return }
        guard recent == nil || !evidence.selection.stretches.isEmpty else { return }
        if recent?.live == true {
            guard value < evidence.selection.length else { return }
            leaveLive()
        }
        offset = min(max(value, 0), evidence.selection.length)
        quiet()
        showFrame()
    }

    func retryFrame() {
        guard allowed(), frameStage == .failed else { return }
        showFrame(retry: true, immediate: true)
    }

    private var stretchWithoutPicture: Int? {
        guard let evidence, let place, evidence.showsScreen(in: place.stretch),
            evidence.frame(at: place) == nil
        else { return nil }
        return place.stretch
    }

    private func waitForPicture() {
        guard awaitsPicture, let stretch = stretchWithoutPicture else { return }
        evidence?.saving.insert(stretch)
    }

    func resumeSelectionFrameWatch() {
        guard recent == nil else { return }
        awaitsPicture = true
        guard var shown = evidence, allowed() else { return }
        shown.saving.formUnion(TimelineEvidence.recent(shown.selection, now: now()))
        evidence = shown
        waitForPicture()
        watchForFrames(token: loadID)
        watchSpeech(token: loadID)
    }

    func checkAgain() {
        guard allowed(), canCheckAgain, var shown = evidence, let place else { return }
        shown.saving.insert(place.stretch)
        evidence = shown
        watchForFrames(token: loadID)
    }

    @discardableResult
    func refreshFrames() async -> Bool {
        guard let context, let current = evidence, !current.saving.isEmpty, allowed() else {
            return false
        }
        let token = loadID
        var counts: [Int: Int] = [:]
        var grown: [Int: TimelineStretch] = [:]
        var fresh: [Int: [TimelineFrame]?] = [:]
        let missing = awaitsPicture ? stretchWithoutPicture : nil
        for index in current.saving.sorted() {
            let stretch = current.selection.stretches[index]
            do {
                let count = try await TimelineEvidence.probe(stretch, context: context)
                counts[index] = count
                if count != probes[index] || index == missing { grown[index] = stretch }
            } catch is TimelineChanged {
                fresh[index] = .some(nil)
            } catch {
                continue
            }
        }
        if !grown.isEmpty,
            let found = try? await TimelineEvidence.frames(in: grown, context: context)
        {
            fresh.merge(found) { kept, _ in kept }
        }
        guard !Task.isCancelled, token == loadID, allowed(), var shown = evidence,
            shown.selection == current.selection
        else { return false }
        var grew = false
        var altered = false
        for (index, result) in fresh {
            guard let frames = result else {
                shown.saving.remove(index)
                probes[index] = nil
                if let newest = TimelineEvidence.newest(in: shown.selection.stretches[index]),
                    case .screen(let id) = newest.source
                {
                    shown.frames[index].removeAll { $0.momentID == id }
                }
                altered = true
                continue
            }
            probes[index] = counts[index]
            if shown.frames[index] != frames {
                shown.frames[index] = frames
                grew = true
            }
        }
        guard grew || altered else { return false }
        evidence = shown
        showFrame()
        return grew
    }

    func seek(toLine source: TimelineSource) {
        guard let target = evidence?.selection.offset(of: source) else { return }
        seek(to: target)
    }

    func step(by seconds: TimeInterval) {
        seek(to: offset + seconds)
    }

    func stepLine(_ delta: Int) {
        guard let evidence else { return }
        let starts = evidence.lines.compactMap { evidence.selection.offset(of: $0.source) }
        if delta > 0 {
            if let next = starts.first(where: { $0 > offset }) { seek(to: next) }
            return
        }
        guard let current = starts.last(where: { $0 <= offset }) else { return }
        let previous = offset - current > 1.5 ? nil : starts.last { $0 < current }
        seek(to: previous ?? current)
    }

    func askForSound() {
        guard sound == .muted, hasSpeech, allowed() else { return }
        soundSelection = SoundRequest(plan: SoundPlan(audio(), gate: gate))
        sound = .asking
    }

    func cancelSound() {
        guard sound == .asking else { return }
        sound = .muted
        soundSelection = nil
    }

    func answerSound(_ shown: SoundRequest, _ choice: SoundRequest.Choice) {
        guard pendingSound?.id == shown.id else { return }
        guard choice == .play, hasSpeech, allowed() else {
            cancelSound()
            return
        }
        let current = SoundPlan(audio(), gate: gate)
        guard current == shown.plan else {
            soundSelection = SoundRequest(plan: current)
            return
        }
        sound = .on
        soundID = UUID()
        quiet()
        sounds = nil
        guard let recent, !playing else { return }
        if recent.live { replay(fromSpeech: true) } else { play() }
    }

    func mute() {
        guard sound != .muted else { return }
        sound = .muted
        soundSelection = nil
        soundID = UUID()
        quiet()
        sounds = sounds.map { ($0.stretch, [:]) }
    }

    func toggleSound() {
        switch sound {
        case .muted: askForSound()
        case .asking: cancelSound()
        case .on: mute()
        }
    }

    func togglePlayback() {
        if playing {
            pause()
        } else if recent?.live == true {
            replay()
        } else {
            play()
        }
    }

    func play() {
        guard allowed(), !playing, let length = evidence?.selection.length, length > 0 else {
            return
        }
        if recent?.live == true {
            replay()
            return
        }
        if offset >= length { seek(to: recent == nil ? 0 : firstContent ?? 0) }
        sounds = nil
        playing = true
        let token = loadID
        playbackTask?.cancel()
        playbackTask = Task { [weak self] in await self?.run(token: token) }
    }

    func pause() {
        playing = false
        preparing = false
        playbackTask?.cancel()
        playbackTask = nil
        quiet()
        sounds = nil
        if localPicture == nil, !localDisplays.isEmpty, localAsked != localTime { showFrame() }
    }

    func settled() async {
        while let task = frameTask {
            await task.value
            guard frameTask != task else { return }
        }
    }

    func finished() async {
        await playbackTask?.value
        await reloadTask?.value
    }

    func watched() async {
        await refreshTask?.value
    }

    func speechWatched() async {
        await speechTask?.value
    }

    @discardableResult
    func refreshSpeech(_ indices: [Int], fresh: Bool = false) async -> Bool {
        guard let context, let current = evidence, allowed() else { return false }
        let token = loadID
        var found: [Int: TimelineScreen?] = [:]
        for index in indices {
            guard let spoken = current.spoken[index] else { continue }
            let span = RecentReplayWindow(start: spoken.start, end: spoken.end)
            let stamp = try? await Task.detached(priority: .utility) {
                try context.database.frameStamp(
                    from: span.start.addingTimeInterval(-TimelineStretch.instantDwell),
                    to: span.end
                )
            }.value
            guard token == loadID else { return false }
            guard fresh || stamp == nil || stamp != speechStamps[index] else { continue }
            let screen = try? await TimelineEvidence.screen(during: span, context: context)
            guard token == loadID else { return false }
            speechStamps[index] = screen == nil ? nil : stamp
            found[index] = .some(screen)
        }
        let local = await findLocal(in: current, window: nil, context: context)
        guard token == loadID, allowed(), evidence?.selection == current.selection else {
            return false
        }
        if found.isEmpty {
            guard local != localDisplays || !local.isEmpty else { return false }
            let grew = local != localDisplays
            useLocal(local)
            showFrame(recheck: true)
            return grew
        }
        useLocal(local)
        guard !found.isEmpty, !Task.isCancelled, token == loadID, allowed(),
            var shown = evidence, shown.selection == current.selection
        else { return false }
        var changed = false
        for (index, screen) in found where shown.spoken[index] != nil {
            let frames = screen?.frames ?? []
            let stretch = screen?.stretch ?? shown.spoken[index]
            guard shown.frames[index] != frames || shown.spoken[index] != stretch else {
                continue
            }
            shown.frames[index] = frames
            shown.spoken[index] = stretch
            changed = true
        }
        guard changed else {
            showFrame(recheck: true)
            return false
        }
        evidence = shown
        showFrame(recheck: true)
        return true
    }

    func stop() {
        opening = nil
        reset()
    }

    private func reset() {
        canAccess = { false }
        liveTask?.cancel()
        liveTask = nil
        fetched = nil
        asked = nil
        window = nil
        staleSince = nil
        soundStale = false
        applied = refreshes
        if let seconds = recent?.seconds { recent = RecentReplay(seconds: seconds) }
        sound = .muted
        soundSelection = nil
        if opening == nil {
            soundControlFocused = false
            backControlFocused = false
            expandControlFocused = false
        }
        soundID = UUID()
        loadID = UUID()
        imageID = UUID()
        playbackTask?.cancel()
        playbackTask = nil
        frameTask?.cancel()
        frameTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        speechTask?.cancel()
        speechTask = nil
        speechStamps = [:]
        cleanupTask?.cancel()
        cleanupTask = nil
        if !reloading {
            reloadTask?.cancel()
            reloadTask = nil
        }
        quiet()
        sounds = nil
        playing = false
        preparing = false
        reader = MomentMovieReader()
        localScreen = LocalPlayScreen()
        localPending = nil
        localInWindow = false
        localAsked = nil
        localPicture = nil
        localStatus = nil
        localDisplays = []
        context = nil
        offloaded = nil
        items = []
        frame = nil
        image = nil
        held = nil
        frameLoading = false
        frameMessage = nil
        evidence = nil
        probes = [:]
        silent = []
        unreached = []
        offset = 0
    }

    private func allowed() -> Bool {
        if canAccess() { return true }
        stop()
        return false
    }

    private func fail() {
        stop()
        loading = false
        message = OpeningProblem.timeline
    }

    private func quiet() {
        for source in leases.keys { sounds?.ready[source]?.stop() }
        leases = [:]
    }

    private func soundStillAllowed() -> Bool {
        guard sound == .on, let soundPlan else { return true }
        let current = SoundPlan(audio(), gate: gate)
        guard current != soundPlan else { return true }
        askAgain(current)
        return false
    }

    private func askAgain(_ current: SoundPlan) {
        pause()
        guard hasSpeech else {
            mute()
            return
        }
        soundID = UUID()
        sound = .asking
        soundSelection = SoundRequest(plan: current)
    }

    private func watchForFrames(token: UUID) {
        refreshTask?.cancel()
        refreshTask = nil
        guard evidence?.saving.isEmpty == false else { return }
        let delay = refreshDelay
        let window = watchWindow
        refreshTask = Task { [weak self] in
            let clock = ContinuousClock()
            let cap = clock.now + window.hold + window.settle * 3
            var deadline = clock.now + window.hold + window.settle
            while clock.now < deadline {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, token == self.loadID, self.evidence?.saving.isEmpty == false
                else { return }
                if await self.refreshFrames() { deadline = min(cap, clock.now + window.settle) }
            }
            guard let self, !Task.isCancelled, token == self.loadID, var shown = self.evidence
            else { return }
            shown.saving = []
            self.evidence = shown
            self.refreshTask = nil
        }
    }

    private func watchSpeech(token: UUID) {
        speechTask?.cancel()
        speechTask = nil
        guard let evidence else { return }
        let moment = now()
        let limit = TimelineEvidence.recentLimit
        let settle = seconds(of: watchWindow.settle)
        let segment = FrameRecorder.segmentDuration(
            environment: ProcessInfo.processInfo.environment
        )
        var spans: [Int: (slow: TimeInterval, firm: TimeInterval)] = [:]
        for (index, stretch) in evidence.spoken {
            let since = moment.timeIntervalSince(stretch.end)
            guard since < limit else { continue }
            spans[index] = (min(segment + settle, limit) - since, limit - since)
        }
        guard !spans.isEmpty else { return }
        let watched = spans
        let delay = refreshDelay
        let backoff = speechBackoff
        let window = watchWindow
        speechTask = Task { [weak self] in
            let clock = ContinuousClock()
            let began = clock.now
            let cap = began + window.hold + window.settle * 3
            var quick = began + window.hold + window.settle
            var vetted = began
            func due() -> [Int] {
                let fast = clock.now < quick
                let elapsed = seconds(of: clock.now - began)
                return watched.filter {
                    elapsed < $0.value.firm && (fast || elapsed < $0.value.slow)
                }.keys.sorted()
            }
            while !due().isEmpty {
                do { try await Task.sleep(for: clock.now < quick ? delay : backoff) } catch {
                    return
                }
                let indices = due()
                guard !indices.isEmpty else { break }
                guard let self, token == self.loadID, self.allowed() else { return }
                let fresh = clock.now - vetted >= backoff
                if fresh { vetted = clock.now }
                if await self.refreshSpeech(indices, fresh: fresh), clock.now < quick {
                    quick = min(cap, clock.now + window.settle)
                }
            }
            guard let self, !Task.isCancelled, token == self.loadID else { return }
            self.speechTask = nil
        }
    }

    private func watchCleanup(token: UUID) {
        cleanupTask?.cancel()
        let delay = cleanupDelay
        cleanupTask = Task { [weak self] in
            while (try? await Task.sleep(for: delay, tolerance: delay / 4)) != nil {
                guard let self, token == self.loadID else { return }
                await self.removeGone()
            }
        }
    }

    func removeGone() async {
        guard let context, let shown = evidence, allowed() else { return }
        let token = loadID
        let picture = frame?.record
        await reader.forgetDeleted(in: context.database)
        guard !Task.isCancelled, token == loadID, allowed() else { return }
        if localPicture == nil, localPending == nil { localScreen = LocalPlayScreen() }
        let found = try? await shown.gone(
            showing: picture,
            sounding: Set(leases.keys).union(sounds?.ready.keys.map { $0 } ?? []),
            database: context.database
        )
        guard let found, !Task.isCancelled, token == loadID, allowed(),
            evidence?.selection == shown.selection
        else { return }
        guard !found.isEmpty else {
            if localPicture != nil { showFrame(recheck: true) }
            return
        }
        if let time = recent == nil ? place?.time : clock,
            found.covers(time, in: shown.selection)
        {
            pause()
        }
        if found.frame, frame?.record == picture {
            image = nil
            held = nil
        }
        if recent != nil {
            for _ in 0..<2 {
                fetched = nil
                await refreshRecent(evenCovered: true)
                guard !Task.isCancelled, token == loadID else { return }
                let kept = found.frame && frame?.record == picture
                guard kept || evidence?.holds(found) == true else { return }
            }
            evidence = nil
            showFrame()
            return
        }
        do {
            let left = try await shown.remaining(
                of: items,
                without: found,
                briefly: around != nil,
                database: context.database
            )
            let loaded = try await TimelineEvidence.load(items: left, context: context)
            let local = await findLocal(in: loaded, window: nil, context: context)
            guard !Task.isCancelled, token == loadID, allowed() else { return }
            items = left
            show(loaded, local: local, token: token)
        } catch {
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            fail()
        }
    }

    private func show(_ fresh: TimelineEvidence, local: Set<UInt32>, token: UUID) {
        guard let old = evidence else { return }
        var loaded = fresh
        if !old.saving.isEmpty {
            loaded.saving = TimelineEvidence.recent(loaded.selection, now: now())
        }
        let landing = loaded.selection.landing(from: old.selection, at: offset)
        if !landing.inside { pause() }
        drop(changedFrom: old.speech, to: loaded.speech)
        evidence = loaded
        offset = landing.offset
        if preparing {
            soundID = UUID()
            quiet()
            sounds = nil
        }
        silent = Self.silent(in: loaded).union(silent.filter { loaded.speech[$0] != nil })
        unreached = unreached.filter { loaded.speech[$0] != nil }
        if let ready = sounds?.ready, let place {
            let wanted = soundPeriods(place.stretch, in: loaded).map(\.source).filter {
                loaded.speech[$0] != nil && !silent.contains($0)
            }
            if sound != .on || wanted.allSatisfy({ ready[$0] != nil }) {
                sounds?.stretch = place.stretch
            } else {
                quiet()
                sounds = nil
            }
        }
        if !hasSpeech { mute() }
        probes = [:]
        speechStamps = [:]
        useLocal(local)
        showFrame(recheck: true)
        watchForFrames(token: token)
        watchSpeech(token: token)
    }

    private func canHold(_ frame: TimelineFrame) -> Bool {
        guard evidence?.frames.contains(where: { $0.contains(frame) }) == true,
            let database = context?.database, let id = frame.record.id,
            (try? database.moments.rowID(for: frame.momentID)) != nil,
            let saved = try? database.video.frame(id: id)
        else { return false }
        return saved == frame.record
    }

    private func recheckHeld() {
        if let held, !canHold(held.frame) { self.held = nil }
    }

    private func watchHeld() {
        guard held != nil, heldTask == nil else { return }
        heldTask = Task { [weak self] in
            while self?.held != nil {
                try? await Task.sleep(for: Self.heldCheck)
                guard self?.allowed() == true else { break }
                self?.recheckHeld()
            }
            self?.heldTask = nil
        }
    }

    private func showFrame(retry: Bool = false, immediate: Bool = false, recheck: Bool = false) {
        recheckHeld()
        let next = isLive ? liveFrame : place.flatMap { evidence?.frame(at: $0) }
        let time = localTime
        let local = next == nil && !localDisplays.isEmpty && context != nil && time != nil
        if local, frame == nil, !retry, let time {
            if !recheck, image != nil, localPicture?.covers(time) == true { return }
            if playing, localPending != nil {
                if localPicture?.covers(time) != true {
                    image = nil
                    localPicture = nil
                }
                return
            }
            if recheck, let pending = localPending, pending.time == time,
                pending.displays == localDisplays,
                pending.preferred == TimelineLocalScreen.preferred(in: evidence, at: place)
            {
                return
            }
            if playing, !recheck, localPicture == nil, let asked = localAsked,
                abs(time.timeIntervalSince(asked)) < TimelineLocalScreen.throttle
            {
                return
            }
            if !recheck, !playing, localPending == nil, localAsked == time, image == nil,
                frameMessage == nil
            {
                return
            }
        }
        let stuck = retry && (next != nil || local) && image == nil && !frameLoading
        let left = localPicture != nil || localStatus != nil || localPending != nil
        guard next != frame || stuck || local || left else { return }
        let kept = local && frame == nil && !retry && (recheck || playing)
        if next == nil || context == nil {
            held = nil
        } else if let image, let frame {
            held = canHold(frame) ? HeldFrame(image: image, frame: frame) : nil
            watchHeld()
        }
        frame = next
        frameMessage = nil
        frameTask?.cancel()
        let token = UUID()
        imageID = token
        localPending = nil
        if !kept || localPicture?.covers(time ?? .distantPast) != true {
            image = nil
            localPicture = nil
        }
        if !kept, !(local && localAsked == time) { localStatus = nil }
        guard let next, let context else {
            frameLoading = false
            frameTask = nil
            if local, let time, let context {
                showLocal(
                    at: time,
                    token: token,
                    context: context,
                    immediate: immediate,
                    recheck: recheck
                )
            } else {
                localAsked = nil
                localStatus = nil
            }
            return
        }
        localAsked = nil
        localPicture = nil
        localStatus = nil
        frameLoading = true
        frameTask = Task { [weak self] in
            await self?.decode(next, token: token, context: context, immediate: immediate)
        }
    }

    private func showLocal(
        at time: Date,
        token: UUID,
        context: CaptureContext,
        immediate: Bool,
        recheck: Bool
    ) {
        let displays = localDisplays
        let preferred = TimelineLocalScreen.preferred(in: evidence, at: place)
        localPending = (time, displays, preferred)
        let settle = !playing && !immediate
        frameLoading = settle && !recheck && image == nil && localStatus == nil
        frameTask = Task { [weak self] in
            do {
                if settle { try await Task.sleep(for: .milliseconds(65)) }
                guard let self, !Task.isCancelled, token == self.imageID, self.allowed() else {
                    return
                }
                await self.beforeLocalLookup()
                let found = try await self.localScreen.show(
                    at: time,
                    among: displays,
                    preferring: preferred,
                    context: context,
                    hidden: { try TimelineLocalScreen.hidden(in: context) },
                    preview: false
                )
                guard !Task.isCancelled, token == self.imageID, self.allowed() else { return }
                guard displays == self.localDisplays,
                    preferred == TimelineLocalScreen.preferred(in: self.evidence, at: self.place)
                else {
                    self.localPending = nil
                    self.localPicture = nil
                    self.image = nil
                    self.frameLoading = false
                    self.showFrame(recheck: true)
                    return
                }
                self.shown(found, asked: time)
            } catch {
                guard let self, !Task.isCancelled, token == self.imageID, self.allowed() else {
                    return
                }
                self.localPending = nil
                guard displays == self.localDisplays,
                    preferred == TimelineLocalScreen.preferred(in: self.evidence, at: self.place)
                else {
                    self.frameLoading = false
                    self.showFrame(recheck: true)
                    return
                }
                self.localAsked = time
                self.frameLoading = false
                self.localPicture = nil
                self.localStatus = nil
                self.image = nil
                self.frameMessage = OpeningProblem.localScreen
            }
        }
    }

    private func useLocal(_ displays: Set<UInt32>) {
        guard displays != localDisplays else { return }
        localDisplays = displays
        guard frame == nil, localPicture != nil else { return }
        localPicture = nil
        image = nil
    }

    private func shown(_ found: LocalPlayShown?, asked time: Date) {
        localPending = nil
        frameLoading = false
        let current = localTime
        if case .picture(let picture, let decoded) = found, frame == nil, let current,
            picture.covers(current)
        {
            localAsked = time
            localStatus = nil
            guard localPicture != picture || image == nil else { return }
            localPicture = picture
            image = NSImage(cgImage: decoded, size: .zero)
            return
        }
        localPicture = nil
        image = nil
        guard current == time || playing else {
            localAsked = nil
            localStatus = nil
            showFrame()
            return
        }
        localAsked = time
        if case .status(let status) = found {
            localStatus = status
        } else {
            localStatus = nil
        }
    }

    private func findLocal(
        in evidence: TimelineEvidence,
        window: RecentReplayWindow?,
        context: CaptureContext
    ) async -> Set<UInt32> {
        let near = TimelineLocalScreen.displays(of: evidence)
        var found = Set<UInt32>()
        for span in TimelineLocalScreen.spans(of: evidence, window: window) {
            let more =
                (try? await localScreen.displays(
                    from: span.start,
                    to: span.end,
                    near: near,
                    context: context,
                    hidden: { try TimelineLocalScreen.hidden(in: context) }
                )) ?? []
            found.formUnion(more)
        }
        return found
    }

    private func decode(
        _ frame: TimelineFrame,
        token: UUID,
        context: CaptureContext,
        immediate: Bool
    ) async {
        do {
            if !playing, !immediate { try await Task.sleep(for: .milliseconds(65)) }
            await beforeDecode()
            guard !Task.isCancelled, token == imageID, allowed() else { return }
            let decoded = try await reader.image(
                frame: frame.record,
                momentID: frame.momentID,
                context: context,
                offloaded: offloaded
            )
            guard !Task.isCancelled, token == imageID, allowed() else { return }
            image = NSImage(cgImage: decoded, size: .zero)
            held = nil
            frameLoading = false
        } catch {
            guard !Task.isCancelled, token == imageID, allowed() else { return }
            held = nil
            frameLoading = false
            frameMessage = OpeningProblem.frame.message(after: error, next: .tryAgain)
        }
    }

    private func run(token: UUID) async {
        while !Task.isCancelled, token == loadID, playing {
            guard allowed() else { return }
            guard let evidence, let place else {
                pause()
                return
            }
            let key = recent == nil ? place.stretch : RecentReplay.chunk(of: place.time)
            if sounds?.stretch != key {
                if carries(into: key, in: evidence) {
                    sounds?.stretch = key
                } else {
                    guard await prepare(key, token: token) else { return }
                }
                continue
            }
            guard soundStillAllowed() else { return }
            sync(at: place, in: evidence)
            guard playing, let elapsed = try? await tick() else { return }
            guard !Task.isCancelled, token == loadID, playing, allowed() else { return }
            advance(by: elapsed)
        }
    }

    private func prepare(_ stretch: Int, token: UUID) async -> Bool {
        guard let evidence, let context else { return false }
        let periods = soundPeriods(stretch, in: evidence)
        let items = Dictionary(uniqueKeysWithValues: periods.map { ($0.source, $0.item) })
        let carried = recent == nil ? [:] : (sounds?.ready ?? [:]).filter { items[$0.key] != nil }
        for source in leases.keys where carried[source] == nil { sounds?.ready[source]?.stop() }
        leases = leases.filter { carried[$0.key] != nil }
        if carried.isEmpty { sounds = nil }
        preparing = true
        defer {
            if token == loadID { preparing = false }
        }
        let asked = soundID
        let began = ContinuousClock.now
        let wanted =
            sound == .on
            ? evidence.speech.filter {
                items[$0.key] != nil && !silent.contains($0.key) && carried[$0.key] == nil
            } : [:]
        do {
            let clips = try await TimelineClip.load(
                wanted,
                items: items,
                context: context,
                offloaded: offloaded
            )
            guard !Task.isCancelled, token == loadID, playing, allowed() else { return false }
            guard asked == soundID else { return true }
            var ready = carried
            for clip in clips {
                if let data = clip.data, let sound = try? makeSound(data) {
                    ready[clip.source] = sound
                } else {
                    silent.insert(clip.source)
                }
                if clip.isUnreached {
                    unreached.insert(clip.source)
                } else {
                    unreached.remove(clip.source)
                }
            }
            if ContinuousClock.now - began > .milliseconds(250) {
                for source in leases.keys { ready[source]?.stop() }
                leases = [:]
            }
            sounds = (stretch, ready)
            return true
        } catch is TimelineChanged {
            guard !Task.isCancelled, token == loadID, allowed() else { return false }
            if recent != nil {
                quiet()
                sounds = (stretch, [:])
                guard !soundStale else { return true }
                soundStale = true
                reloadTask = Task { [weak self] in await self?.refreshRecent() }
                return true
            }
            pause()
            reloadTask = Task { [weak self] in await self?.reload() }
            return false
        } catch {
            guard !Task.isCancelled, token == loadID, allowed() else { return false }
            fail()
            return false
        }
    }

    private func reload() async {
        guard !Task.isCancelled, let context else { return }
        let kept = currentLine
        let consent = sound == .on ? soundSelection : nil
        reloading = true
        defer { reloading = false }
        await load(items: items, context: context, offloaded: offloaded, canAccess: canAccess)
        if let consent, hasSpeech, canShow {
            sound = .on
            soundSelection = consent
        }
        if let kept { seek(toLine: kept) }
    }

    private func sync(at place: TimelinePlace, in evidence: TimelineEvidence) {
        guard let ready = sounds?.ready else { return }
        for period in evidence.selection.stretches[place.stretch].periods {
            guard let sound = ready[period.source] else { continue }
            let local = place.time.timeIntervalSince(period.start)
            let wanted = period.contains(place.time) && local < sound.duration
            if wanted, leases[period.source] == nil {
                guard self.sound == .on, let soundPlan else { return }
                switch soundPlan.start(on: gate, { sound.play(from: local) }) {
                case .playing(let lease):
                    leases[period.source] = lease
                case .changed:
                    askAgain(SoundPlan(audio(), gate: gate))
                    return
                case .failed:
                    silent.insert(period.source)
                    sounds?.ready[period.source] = nil
                }
            } else if !wanted, leases[period.source] != nil {
                sound.stop()
                leases[period.source] = nil
            }
        }
    }

    private func advance(by elapsed: TimeInterval) {
        guard let selection = evidence?.selection, let place else { return }
        let end = selection.starts[place.stretch] + selection.stretches[place.stretch].length
        let next = offset + max(elapsed, 0)
        if next < end {
            offset = next
        } else if recent != nil {
            goLive()
            return
        } else {
            quiet()
            offset = min(end, selection.length)
            if end >= selection.length {
                playing = false
                playbackTask = nil
            }
        }
        showFrame()
    }
}

extension TimelinePlayerModel {
    var clock: Date? {
        window.map { $0.start.addingTimeInterval(min(max(offset, 0), $0.duration)) }
    }

    var isLive: Bool { recent?.live == true }

    var hasRecentContent: Bool {
        guard let evidence else { return false }
        return !evidence.selection.periods.isEmpty
            || (localInWindow && evidence.selection.length > 0)
    }

    var captureState: RecentCapture? {
        guard let capture else { return nil }
        return capture()
    }

    var lastFrameAt: Date? { evidence?.frames.last?.last?.record.capturedAt }

    func frameAge(at now: Date) -> TimeInterval? {
        guard isLive, image != nil, let frame else { return nil }
        return max(0, now.timeIntervalSince(frame.record.capturedAt))
    }

    func behind(at now: Date) -> TimeInterval? {
        guard let recent, !recent.live, let clock else { return nil }
        return max(0, now.timeIntervalSince(clock))
    }

    func awaitingSpeech(at now: Date) -> Bool {
        let sound = audio()
        guard let evidence, let clock, now.timeIntervalSince(clock) < RecentReplay.speechLag,
            captureState != .paused, !(sound.recording.isEmpty && sound.unknown.isEmpty)
        else { return false }
        let since = now.addingTimeInterval(-RecentReplay.speechLag)
        return !evidence.selection.periods.contains {
            $0.source.track != .screen && $0.end >= since
        }
    }

    func configureRecent(seconds: TimeInterval) {
        opening = nil
        recent = RecentReplay(seconds: seconds)
    }

    func chooseSpan(_ seconds: TimeInterval) {
        guard var mode = recent, allowed() else { return }
        let snapped = RecentReplay.snapped(seconds)
        guard snapped != mode.seconds else { return }
        mode.seconds = snapped
        recent = mode
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in await self?.refreshRecent() }
    }

    func goLive() {
        guard var mode = recent, !mode.live, allowed() else { return }
        pause()
        mode.live = true
        mode.end = nil
        recent = mode
        if let window { offset = window.duration }
        showFrame()
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in await self?.refreshRecent() }
    }

    func replay(fromSpeech: Bool = false) {
        guard recent != nil, allowed(), let evidence else { return }
        let speech = evidence.selection.periods.filter { $0.source.track != .screen }
        let target: TimeInterval? =
            if fromSpeech, let last = speech.max(by: { $0.start < $1.start }) {
                evidence.selection.offset(of: last.source)
            } else {
                firstContent
            }
        guard let target else { return }
        seek(to: target)
        play()
    }

    func setReplayCovered(_ covered: Bool) {
        if covered { opening = nil }
        guard recent != nil, replayCovered != covered else { return }
        replayCovered = covered
        if covered {
            applied = refreshes
            liveTask?.cancel()
            liveTask = nil
        } else if context != nil {
            asked = nil
            watchLive(token: loadID, refreshNow: true)
        }
    }

    func refreshRecent(evenCovered: Bool = false) async {
        guard evenCovered || !replayCovered, let context, let mode = recent, allowed() else {
            return
        }
        let token = loadID
        refreshes += 1
        let mine = refreshes
        let moment = now()
        let window = mode.window(now: moment)
        let previous = fetched
        let partial =
            previous.map {
                moment.timeIntervalSince($0.full) < RecentReplay.fullEvery
                    && $0.from <= window.start && $0.through >= window.start
            } ?? false
        let from =
            partial
            ? max(
                window.start,
                (previous?.through ?? window.start).addingTimeInterval(-RecentReplay.overlap)
            ) : window.start
        do {
            let tail = try await RecentReplayWindow.items(
                in: RecentReplayWindow(start: from, end: window.end),
                context: context
            )
            guard !Task.isCancelled, token == loadID, recent == mode, mine > applied, allowed()
            else { return }
            let items =
                partial
                ? RecentReplay.merged(
                    previous?.items ?? [],
                    tail: tail,
                    from: from,
                    start: window.start
                ) : tail
            var loaded = try await TimelineEvidence.load(
                items: items,
                context: context,
                window: window
            )
            let local = await findLocal(in: loaded, window: window, context: context)
            var inWindow = false
            if !local.isEmpty {
                inWindow = await TimelineLocalScreen.shows(in: window, context: context)
            }
            guard !Task.isCancelled, token == loadID, recent == mode, mine > applied, allowed()
            else { return }
            if loaded.selection.stretches.isEmpty, inWindow,
                let silent = TimelineSelection(silent: window)
            {
                loaded.selection = silent
                loaded.frames = [[]]
            }
            useLocal(local)
            localInWindow = inWindow
            applied = mine
            staleSince = nil
            if soundStale {
                soundStale = false
                quiet()
                sounds = nil
            }
            loaded.unavailable = []
            let kept = clock
            drop(changedFrom: evidence?.speech ?? [:], to: loaded.speech)
            fetched = (
                items,
                partial ? previous?.from ?? window.start : window.start,
                window.end,
                partial ? previous?.full ?? moment : moment
            )
            evidence = loaded
            if !hasSpeech { cancelSound() }
            self.window = window
            silent = Self.silent(in: loaded).union(silent.filter { loaded.speech[$0] != nil })
            unreached = unreached.filter { loaded.speech[$0] != nil }
            if mode.live {
                offset = window.duration
            } else if let kept {
                offset = min(max(kept.timeIntervalSince(window.start), 0), window.duration)
            }
            loading = false
            if !replayCovered { askSave(window) }
            showFrame(recheck: true)
        } catch {
            guard !Task.isCancelled, token == loadID, mine > applied, canAccess() else { return }
            guard evidence != nil else {
                fail()
                return
            }
            if staleSince == nil { staleSince = moment }
            quiet()
            sounds = nil
        }
    }

    private func drop(
        changedFrom old: [TimelineSource: TimelineSpeech],
        to new: [TimelineSource: TimelineSpeech]
    ) {
        guard var current = sounds else { return }
        for (source, sound) in current.ready where new[source] == nil || new[source] != old[source]
        {
            if leases[source] != nil {
                sound.stop()
                leases[source] = nil
            }
            current.ready[source] = nil
        }
        sounds = current
    }

    private static func silent(in loaded: TimelineEvidence) -> Set<TimelineSource> {
        Set(
            loaded.selection.periods.map(\.source).filter {
                if case .speech = $0 { loaded.speech[$0] == nil } else { false }
            }
        )
    }

    private var screenSeen: Date? {
        guard let newest = evidence?.frames.last?.last else { return nil }
        let ended = evidence?.selection.periods
            .filter { $0.source == .screen(newest.momentID) }
            .map(\.end).max()
        return max(newest.record.capturedAt, ended ?? newest.record.capturedAt)
    }

    private var liveFrame: TimelineFrame? {
        guard let window, let screenSeen,
            window.end.timeIntervalSince(screenSeen) <= RecentReplay.liveHold
        else { return nil }
        return evidence?.frames.last?.last
    }

    private var firstContent: TimeInterval? {
        guard let evidence else { return nil }
        guard let first = evidence.selection.periods.min(by: { $0.start < $1.start }) else {
            return !localInWindow || evidence.selection.length <= 0 ? nil : 0
        }
        return evidence.selection.offset(of: first.source)
    }

    private var recentStage: Stage {
        guard let evidence, let clock else { return .loading }
        if isLive || now().timeIntervalSince(clock) < RecentReplay.savingLag {
            switch captureState {
            case .paused: return .paused
            case .screenOff: return .screenOff
            case .screenFailed: return .screenFailed
            case .recording: return isLive && lastFrameAt != nil ? .missing : .saving
            case nil: return isLive && lastFrameAt != nil ? .missing : .checking
            }
        }
        let speaking = evidence.selection.periods.contains {
            $0.source.track != .screen && $0.contains(clock)
        }
        return speaking ? .speechOnly : .missing
    }

    private func loadRecent(
        context: CaptureContext,
        offloaded: OffloadedMedia?,
        canAccess: @escaping @MainActor () -> Bool
    ) async {
        stop()
        self.canAccess = canAccess
        self.context = context
        self.offloaded = offloaded
        let token = UUID()
        loadID = token
        loading = true
        message = nil
        await refreshRecent()
        guard token == loadID else { return }
        guard !Task.isCancelled, canAccess() else {
            stop()
            return
        }
        watchCleanup(token: token)
        guard !replayCovered, liveTask == nil else { return }
        guard evidence != nil else {
            fail()
            return
        }
        watchLive(token: token)
    }

    private func watchLive(token: UUID, refreshNow: Bool = false) {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            if refreshNow, !Task.isCancelled, token == self?.loadID {
                await self?.refreshRecent()
            }
            while !Task.isCancelled {
                guard let step = self?.recent?.refresh else { return }
                do { try await Task.sleep(for: step) } catch { return }
                guard let self, token == self.loadID else { return }
                await self.refreshRecent()
            }
        }
    }

    private func leaveLive() {
        guard var mode = recent, mode.live else { return }
        mode.live = false
        mode.end = window?.end ?? now()
        recent = mode
    }

    private func askSave(_ window: RecentReplayWindow) {
        guard let requestSave, window.end > window.start else { return }
        guard let asked else {
            asked = window.start...window.end
            requestSave(window.start...window.end)
            return
        }
        if window.start < asked.lowerBound { requestSave(window.start...asked.lowerBound) }
        if window.end > asked.upperBound { requestSave(asked.upperBound...window.end) }
        self.asked = min(asked.lowerBound, window.start)...max(asked.upperBound, window.end)
    }

    private func soundPeriods(_ key: Int, in evidence: TimelineEvidence) -> [TimelinePeriod] {
        guard recent != nil else { return evidence.selection.stretches[key].periods }
        let lower = Date(timeIntervalSince1970: TimeInterval(key) * RecentReplay.chunk)
        let upper = lower.addingTimeInterval(RecentReplay.chunk)
        return evidence.selection.periods.filter {
            $0.source.track != .screen && $0.start < upper && $0.end > lower
        }
    }

    private func carries(into key: Int, in evidence: TimelineEvidence) -> Bool {
        guard recent != nil, let sounds else { return false }
        guard sound == .on else { return true }
        let wanted = soundPeriods(key, in: evidence).map(\.source).filter {
            !silent.contains($0) && evidence.speech[$0] != nil
        }
        return wanted.allSatisfy { sounds.ready[$0] != nil }
    }
}

private func seconds(of duration: Duration) -> TimeInterval {
    let parts = duration.components
    return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
}
