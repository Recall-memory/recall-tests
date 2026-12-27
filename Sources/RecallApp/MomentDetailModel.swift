import AVFoundation
import AppKit
import Observation
import RecallAudio
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

@MainActor @Observable
final class MomentDetailModel {
    var snapshot: MomentDetailSnapshot?
    var image: NSImage?
    private(set) var scrubRevision: UUID?
    private(set) var frameIndex = 0 {
        didSet {
            guard frameIndex != oldValue else { return }
            image = nil
            frameLoading = frame != nil
            imageID = UUID()
        }
    }
    var loading = true
    var frameLoading = false
    private(set) var waitingForFrames = false
    private var momentID: UUID?
    private var canAccess: @MainActor () -> Bool = { false }
    var message: String?
    var previewMessage: String?
    var audioMessage: String?
    private(set) var matches = SearchMatches()
    private(set) var captured: CapturedText?
    private(set) var match: Int?
    private(set) var matchJumps = 0
    private var playback: PreviewAudioGate.Playback?
    var playing: Bool { playback != nil }
    private(set) var sound = TimelinePlayerModel.Sound.muted
    private var soundSelection: SoundRequest?
    var soundPlan: SoundPlan? { soundSelection?.plan }
    var pendingSound: SoundRequest? { sound == .asking ? soundSelection : nil }
    private var audio: @MainActor () -> AudioCapture = { .unknown }
    private let gate: PreviewAudioGate
    var position: TimeInterval = 0
    var audioRange: ClosedRange<TimeInterval>?
    private(set) var screen: TimelineScreen?
    private(set) var screenFrame: TimelineFrame?
    private(set) var localPicture: LocalPicture?
    @ObservationIgnored private(set) var isSaved: @MainActor () throws -> Bool = { false }
    private var localDisplays: Set<UInt32> = []
    private var localScreen = LocalPlayScreen()
    private var localAsked: (token: UUID, time: Date)?
    private var spokenAt: Date?
    private var context: CaptureContext?
    private var player: AVAudioPlayer?
    private var loadID = UUID()
    private var imageID = UUID()
    private var reader = MomentMovieReader()
    private var offloaded: OffloadedMedia?
    private var playbackTask: Task<Void, Never>?
    private var screenTask: Task<Void, Never>?

    init(gate: PreviewAudioGate = .shared) {
        self.gate = gate
    }

    var canShowDetails: Bool {
        snapshot != nil && message == nil && canAccess()
    }

    var frame: FrameRecord? {
        guard let frames = snapshot?.frames, frames.indices.contains(frameIndex) else { return nil }
        return frames[frameIndex]
    }

    static let frameCaption = "Nearby frame"

    var frameAccessibilityLabel: String? {
        guard canShowDetails, image != nil,
            let saved = frame?.capturedAt ?? localPicture?.capturedAt
        else { return nil }
        let time = saved.formatted(date: .abbreviated, time: .standard)
        return "\(Self.frameCaption), \(time). The captured text may differ."
    }

    var screenSaved: Date? {
        screenFrame?.record.capturedAt ?? localPicture?.capturedAt
    }

    var screenAge: TimeInterval? {
        guard image != nil, let saved = screenSaved, let spokenAt else { return nil }
        let shown = spokenAt.addingTimeInterval(position)
        return max(0, shown.timeIntervalSince(saved))
    }

    var screenAccessibilityLabel: String? {
        guard canShowDetails, image != nil, let saved = screenSaved else { return nil }
        let time = saved.formatted(date: .abbreviated, time: .standard)
        let kind = localPicture == nil ? "Screen frame" : "Local-only screen frame"
        let whole = Int(screenAge ?? 0)
        guard whole >= 1 else { return "\(kind) saved at \(time)" }
        let unit = whole == 1 ? "second" : "seconds"
        return "\(kind) saved at \(time), \(whole) \(unit) before this point"
    }

    func load(
        item: SearchItem,
        context: CaptureContext,
        request: SearchRequest? = nil,
        offloaded: OffloadedMedia? = nil,
        canAccess: @escaping @MainActor () -> Bool = { true },
        audio: @escaping @MainActor () -> AudioCapture = { .unknown },
        now: Date = Date(),
        wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard !Task.isCancelled, canAccess() else { return }
        stop()
        self.canAccess = canAccess
        self.audio = audio
        self.offloaded = offloaded
        let token = UUID()
        loadID = token
        defer {
            if token == loadID, Task.isCancelled || !canAccess() { stop() }
        }
        loading = true
        message = nil
        previewMessage = nil
        audioMessage = nil
        do {
            let loaded = try await MomentDetailSnapshot.load(item: item, context: context)
            let found = await Self.matches(for: item, request: request)
            let layout = await Self.layout(of: item)
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            matches = found
            if let layout { matches.follow(layout) }
            captured = layout
            snapshot = loaded
            isSaved = {
                try TimelineEvidence.checkSaved(item.source, database: context.database)
            }
            loading = false
            switch item.source {
            case .screen(let moment):
                momentID = moment.id
                var frames = loaded.frames
                var local = frames.isEmpty ? await localPreview(of: moment, context: context) : nil
                guard !Task.isCancelled, token == loadID, canAccess() else { return }
                if frames.isEmpty, local == nil, context.visualRecord.enabled {
                    let age = now.timeIntervalSince(moment.timestamp)
                    let segment = FrameRecorder.segmentDuration(
                        environment: ProcessInfo.processInfo.environment
                    )
                    var remaining = age >= 0 ? segment + 30 - age : 0
                    while frames.isEmpty, local == nil, remaining > 0 {
                        waitingForFrames = true
                        let delay = min(5, remaining)
                        try await wait(.seconds(delay))
                        guard !Task.isCancelled, token == loadID, canAccess() else { return }
                        remaining -= delay
                        frames = try await MomentDetailSnapshot.frames(
                            for: moment,
                            database: context.database
                        )
                        if frames.isEmpty {
                            local = await localPreview(of: moment, context: context)
                        }
                        guard !Task.isCancelled, token == loadID, canAccess() else { return }
                    }
                    waitingForFrames = false
                    snapshot?.frames = frames
                }
                frameIndex =
                    frames.indices.min {
                        abs(frames[$0].capturedAt.timeIntervalSince(item.time))
                            < abs(frames[$1].capturedAt.timeIntervalSince(item.time))
                    } ?? 0
                if frames.isEmpty, let local {
                    localPicture = local.picture
                    image = NSImage(cgImage: local.image, size: .zero)
                } else {
                    await loadFrame(context: context)
                }
            case .audio(let record):
                await loadAudio(record: record, context: context, token: token)
                guard !Task.isCancelled, token == loadID, canAccess() else { return }
                await loadScreen(record: record, context: context, now: now, wait: wait)
            }
        } catch {
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            close(saying: OpeningProblem.moment.message(after: error))
        }
    }

    private func showGone() {
        close(saying: "This moment is no longer available.")
    }

    private func close(saying text: String) {
        stop()
        loading = false
        message = text
    }

    func watch(item: SearchItem, context: CaptureContext, every interval: Duration = .seconds(2))
        async
    {
        while (try? await Task.sleep(for: interval, tolerance: interval / 4)) != nil {
            await recheck(item: item, context: context)
        }
    }

    func recheck(item: SearchItem, context: CaptureContext) async {
        guard let snapshot, canAccess() else { return }
        let token = loadID
        let shown = screenFrame
        let chosen = frame
        let present = try? await snapshot.present(
            with: item,
            showing: shown?.momentID,
            database: context.database
        )
        let hasFrame = await Self.isStored(shown?.record, in: context.database)
        let hasChosen = await Self.isStored(chosen, in: context.database)
        guard let present, !Task.isCancelled, token == loadID, canAccess() else { return }
        guard present.has(item.source) else { return showGone() }
        var kept = self.snapshot
        kept?.keep(present)
        if kept?.moments != self.snapshot?.moments
            || kept?.transcripts != self.snapshot?.transcripts
        {
            self.snapshot = kept
        }
        if let shown, shown.record == screenFrame?.record,
            !hasFrame || !present.has(shown.momentID, wasEmptied: true)
        {
            clearPicture()
        }
        if chosen != nil, chosen == frame, !hasChosen { clearPicture() }
        guard let picture = localPicture else { return }
        let isKept = await Self.stillSaved(picture, in: context)
        guard !isKept, !Task.isCancelled, token == loadID, canAccess(), localPicture == picture
        else { return }
        localPicture = nil
        localScreen = LocalPlayScreen()
        guard screen != nil else {
            image = nil
            return
        }
        showScreen(changedDisplays: true)
    }

    private func localPreview(of moment: Moment, context: CaptureContext) async -> (
        picture: LocalPicture, image: CGImage
    )? {
        let time = moment.timestamp.addingTimeInterval(1)
        let displays = try? await localScreen.displays(
            from: moment.timestamp,
            to: time,
            near: [],
            context: context,
            hidden: { ShareFilter() }
        )
        guard let displays, !displays.isEmpty else { return nil }
        let found = try? await localScreen.show(
            at: time,
            among: displays,
            preferring: nil,
            context: context,
            hidden: { ShareFilter() },
            preview: true
        )
        guard case .picture(let picture, let image) = found else { return nil }
        return (picture, image)
    }

    private func clearPicture() {
        screenTask?.cancel()
        imageID = UUID()
        image = nil
        frameLoading = false
        previewMessage = "This frame is no longer available."
    }

    @concurrent
    private static func isStored(_ frame: FrameRecord?, in database: RecallDatabase) async -> Bool {
        guard let id = frame?.id else { return true }
        do {
            return try database.video.frame(id: id) == frame
        } catch {
            return true
        }
    }

    @concurrent
    private static func stillSaved(_ picture: LocalPicture, in context: CaptureContext) async
        -> Bool
    {
        do {
            try LocalPlayLookup(context: context, hidden: ShareFilter()).recheck(picture)
            return true
        } catch {
            return false
        }
    }

    private static func matches(for item: SearchItem, request: SearchRequest?) async
        -> SearchMatches
    {
        guard let request, item.foundBy.contains(.keyword) else { return SearchMatches() }
        let text = item.text
        return await Task.detached(priority: .userInitiated) {
            SearchMatches(of: request, in: text)
        }.value
    }

    private static func layout(of item: SearchItem) async -> CapturedText? {
        guard case .screen(let moment) = item.source, !moment.text.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) { CapturedText(moment.text) }.value
    }

    var canShowMatch: Bool { canShowDetails && momentID != nil && !matches.stops.isEmpty }

    @discardableResult
    func showNextMatch() -> Bool {
        guard canShowMatch else { return false }
        match = match.map { ($0 + 1) % matches.stops.count } ?? 0
        matchJumps += 1
        return true
    }

    func scrub(to index: Int) {
        guard index != frameIndex, canShowDetails, snapshot?.frames.indices.contains(index) == true
        else { return }
        frameIndex = index
        scrubRevision = UUID()
    }

    func loadFrame(context: CaptureContext) async {
        guard !Task.isCancelled, let momentID, canAccess() else { return }
        let token = UUID()
        imageID = token
        image = nil
        previewMessage = nil
        guard let frame else {
            frameLoading = false
            previewMessage = "No saved preview for this moment."
            return
        }
        frameLoading = true
        do {
            try await Task.sleep(for: .milliseconds(65))
            guard token == imageID, canAccess() else { return }
            let decoded = try await reader.image(
                frame: frame,
                momentID: momentID,
                context: context,
                offloaded: offloaded
            )
            guard !Task.isCancelled, token == imageID, canAccess() else { return }
            image = NSImage(cgImage: decoded, size: .zero)
            frameLoading = false
        } catch {
            guard !Task.isCancelled, token == imageID, canAccess() else { return }
            frameLoading = false
            previewMessage = OpeningProblem.frame.message(after: error)
        }
    }

    private func loadAudio(record: TranscriptRecord, context: CaptureContext, token: UUID) async {
        let offloaded = self.offloaded
        do {
            let (range, data) = try await Task.detached(priority: .userInitiated) {
                guard let id = record.audioSegmentID,
                    let segment = try context.database.audioSegments.segment(id: id),
                    let range = MomentDetailTimeline.audioRange(
                        record: record,
                        segment: segment,
                        duration: segment.endedAt.timeIntervalSince(segment.startedAt)
                    )
                else { throw CocoaError(.fileReadCorruptFile) }
                try await offloaded?.ensure(segment.file) {
                    try context.database.audioSegments.segment(id: id) == segment
                }
                return (range, try context.mediaFiles.store().read(segment.file))
            }.value
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            let clip = try await BoundedAudio.clip(data: data, range: range)
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            let audio = try AVAudioPlayer(data: clip)
            guard audio.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
            player = audio
            audioRange = 0...audio.duration
            position = 0
        } catch {
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            audioMessage = OpeningProblem.audio(after: error)
        }
    }

    private func loadScreen(
        record: TranscriptRecord,
        context: CaptureContext,
        now: Date,
        wait: @MainActor (Duration) async throws -> Void
    ) async {
        guard record.endedAt > record.startedAt else {
            previewMessage = "No saved frame during this speech."
            return
        }
        let token = loadID
        let window = RecentReplayWindow(start: record.startedAt, end: record.endedAt)
        spokenAt = record.startedAt
        self.context = context
        let age = now.timeIntervalSince(record.endedAt)
        let segment = FrameRecorder.segmentDuration(
            environment: ProcessInfo.processInfo.environment
        )
        var remaining = context.visualRecord.enabled && age >= 0 ? segment + 30 - age : 0
        do {
            while true {
                let found = try await TimelineEvidence.screen(during: window, context: context)
                let local =
                    (try? await localScreen.displays(
                        from: window.start,
                        to: window.end,
                        near: Set(found.frames.map(\.record.displayID)),
                        context: context,
                        hidden: { ShareFilter() }
                    )) ?? []
                guard !Task.isCancelled, token == loadID, canAccess() else { return }
                if found != screen || local != localDisplays {
                    let changedDisplays = local != localDisplays
                    screen = found
                    localDisplays = local
                    showScreen(changedDisplays: changedDisplays)
                }
                guard remaining > 0 else { break }
                waitingForFrames = found.frames.isEmpty
                let delay = min(5, remaining)
                try await wait(.seconds(delay))
                guard !Task.isCancelled, token == loadID, canAccess() else { return }
                remaining -= delay
            }
            waitingForFrames = false
        } catch {
            guard !Task.isCancelled, token == loadID, canAccess() else { return }
            screenTask?.cancel()
            screenTask = nil
            imageID = UUID()
            screen = nil
            screenFrame = nil
            image = nil
            frameLoading = false
            waitingForFrames = false
            previewMessage = OpeningProblem.speechScreen
        }
    }

    func settled() async {
        await screenTask?.value
    }

    private func showScreen(changedDisplays: Bool = false) {
        guard let screen, let spokenAt, canAccess() else { return }
        let time = spokenAt.addingTimeInterval(position)
        let next = screen.frame(at: time)
        let local = !localDisplays.isEmpty
        if next == nil, screenFrame == nil, local, !changedDisplays {
            if localPicture?.covers(time) == true { return }
            if playing, let asked = localAsked, localPicture == nil,
                asked.token == imageID || abs(time.timeIntervalSince(asked.time)) < 0.5
            {
                return
            }
        }
        guard next != screenFrame || (next == nil && (local || localAsked != nil)) else { return }
        screenFrame = next
        localPicture = nil
        screenTask?.cancel()
        let token = UUID()
        imageID = token
        image = nil
        guard let next, let context else {
            frameLoading = false
            screenTask = nil
            if let context, local {
                showLocal(at: time, token: token, context: context)
            } else {
                previewMessage = nil
                localAsked = nil
            }
            return
        }
        previewMessage = nil
        frameLoading = true
        let settle = !playing
        screenTask = Task { [weak self] in
            do {
                if settle { try await Task.sleep(for: .milliseconds(65)) }
                guard let self, token == self.imageID, self.canAccess() else { return }
                let decoded = try await self.reader.image(
                    frame: next.record,
                    momentID: next.momentID,
                    context: context,
                    offloaded: self.offloaded
                )
                guard !Task.isCancelled, token == self.imageID, self.canAccess() else { return }
                self.image = NSImage(cgImage: decoded, size: .zero)
                self.frameLoading = false
            } catch {
                guard let self, !Task.isCancelled, token == self.imageID, self.canAccess() else {
                    return
                }
                self.frameLoading = false
                self.previewMessage = OpeningProblem.frame.message(after: error)
            }
        }
    }

    private func showLocal(at time: Date, token: UUID, context: CaptureContext) {
        localAsked = (token, time)
        let displays = localDisplays
        let shown = Set(screen?.frames.map(\.record.displayID) ?? [])
        let preferred = shown.count == 1 ? shown.first : nil
        let settle = !playing
        frameLoading = settle
        screenTask = Task { [weak self] in
            do {
                if settle { try await Task.sleep(for: .milliseconds(65)) }
                guard let self, token == self.imageID, self.canAccess() else { return }
                let found = try await self.localScreen.show(
                    at: time,
                    among: displays,
                    preferring: preferred,
                    context: context,
                    hidden: { ShareFilter() },
                    preview: true
                )
                guard !Task.isCancelled, token == self.imageID, self.canAccess() else { return }
                self.localAsked = (UUID(), time)
                self.frameLoading = false
                let now = self.spokenAt?.addingTimeInterval(self.position) ?? time
                var current = now == time || self.playing
                if case .picture(let picture, _) = found { current = picture.covers(now) }
                guard current else {
                    self.localAsked = nil
                    self.showScreen()
                    return
                }
                switch found {
                case .picture(let picture, let decoded):
                    self.localPicture = picture
                    self.image = NSImage(cgImage: decoded, size: .zero)
                    self.previewMessage = nil
                case .status(let status):
                    self.previewMessage = status.message
                case nil:
                    self.previewMessage = nil
                }
            } catch {
                guard let self, !Task.isCancelled, token == self.imageID, self.canAccess() else {
                    return
                }
                self.localAsked = (UUID(), time)
                self.frameLoading = false
                self.previewMessage = OpeningProblem.localScreen
            }
        }
    }

    func togglePlayback() {
        guard canAccess() else {
            stop()
            return
        }
        guard let player, let range = audioRange else { return }
        if playing {
            player.pause()
            playback = nil
            playbackTask?.cancel()
            showScreen()
        } else {
            guard sound == .on, let soundPlan else {
                askForSound()
                return
            }
            guard soundStillAllowed() else { return }
            if position >= range.upperBound { seek(to: range.lowerBound) }
            switch soundPlan.start(on: gate, { player.play() }) {
            case .playing(let lease):
                playback = lease
            case .changed:
                askAgain()
                return
            case .failed:
                audioRange = nil
                audioMessage = "This audio could not be played."
                return
            }
            playbackTask?.cancel()
            playbackTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    guard let self, let player = self.player, let range = self.audioRange else {
                        return
                    }
                    guard self.canAccess() else {
                        self.stop()
                        return
                    }
                    guard self.soundStillAllowed() else { return }
                    self.position = min(player.currentTime, range.upperBound)
                    if player.currentTime >= range.upperBound || !player.isPlaying {
                        self.position = range.upperBound
                        player.pause()
                        self.playback = nil
                        self.showScreen()
                        return
                    }
                    self.showScreen()
                }
            }
        }
    }

    func askForSound() {
        guard sound == .muted, audioRange != nil, canAccess() else { return }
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
        guard choice == .play, audioRange != nil, canAccess() else {
            cancelSound()
            return
        }
        let current = SoundPlan(audio(), gate: gate)
        guard current == shown.plan else {
            soundSelection = SoundRequest(plan: current)
            return
        }
        sound = .on
        togglePlayback()
    }

    private func soundStillAllowed() -> Bool {
        guard let soundPlan, SoundPlan(audio(), gate: gate) != soundPlan else { return true }
        askAgain()
        return false
    }

    private func askAgain() {
        player?.pause()
        playbackTask?.cancel()
        playbackTask = nil
        playback = nil
        sound = .asking
        soundSelection = SoundRequest(plan: SoundPlan(audio(), gate: gate))
        showScreen()
    }

    func seek(to value: TimeInterval) {
        guard let range = audioRange else { return }
        position = min(max(value, range.lowerBound), range.upperBound)
        player?.currentTime = position
        showScreen()
    }

    func stop() {
        isSaved = { false }
        canAccess = { false }
        momentID = nil
        screenTask?.cancel()
        screenTask = nil
        screen = nil
        screenFrame = nil
        localPicture = nil
        localDisplays = []
        localAsked = nil
        localScreen = LocalPlayScreen()
        spokenAt = nil
        context = nil
        scrubRevision = nil
        waitingForFrames = false
        frameLoading = false
        loadID = UUID()
        imageID = UUID()
        reader = MomentMovieReader()
        offloaded = nil
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        audioRange = nil
        playback = nil
        sound = .muted
        soundSelection = nil
        image = nil
        matches = SearchMatches()
        captured = nil
        match = nil
        snapshot = nil
    }
}
