import AppKit
import Foundation
import Observation
import RecallAudio
import os

struct MeetingOffer: Equatable {
    let id: UUID
    let endpoint: MeetingEndpoint
    var addsSound = true
    var privateWindowsLeftOut = false

    var menuTitle: String {
        guard addsSound else { return "Use My Microphone Only" }
        return switch endpoint.app {
        case .meet: "Record All Browser Sound During Call"
        case .teams, .webex, .zoom: "Allow This App’s Audio During Call"
        }
    }

    var explanation: String {
        guard addsSound else {
            let why =
                privateWindowsLeftOut
                ? "Your settings leave out private windows, and Recall can’t always tell if a hidden browser window is private."
                : "It may be excluded or hidden from AI apps, or Recall may need Screen Recording permission."
            return
                "Recall will use the microphone transcript already being recorded. \(endpoint.app.displayName)’s sound stays off. \(why) Other people may be missing, but your microphone can hear them through your speakers. Get everyone’s consent first."
        }
        return switch endpoint.app {
        case .zoom:
            "Recall will use your microphone notes, unless the microphone is off. If the call is confirmed, it will add Zoom’s sound, including other windows. Get everyone’s consent first."
        case .meet:
            "Recall will record sound from every tab in this browser, not only Meet, until the call ends. Private windows are included. Another call in this browser can keep it going. If Recall sees a blocked site or an unreadable window that your settings leave out, it leaves that sound out and uses only your microphone, unless the microphone is off. Get everyone’s consent first."
        case .teams, .webex:
            "If the call is confirmed, Recall will add sound from this app, including other windows. Get everyone’s consent first."
        }
    }
}

struct MeetingReview: Equatable {
    let id: UUID
    let app: MeetingApp
    let start: Date
    let end: Date
    var noticed: Date?
    var microphoneOnly = false
    var soundLost = false
    var soundCameLate = false
}

enum MeetingNotice: String {
    case audioStopped =
        "Meeting audio stopped or couldn’t start. Check recording access and exclusions. If a browser is open, quit it before the next call."
    case notConfirmed = "Call not confirmed. Meeting audio stayed off."
    case microphone = "These notes need a working microphone."

    var menuTitle: String {
        switch self {
        case .audioStopped: "Meeting Audio Stopped…"
        case .notConfirmed: "Call Not Confirmed…"
        case .microphone: "Check Microphone…"
        }
    }
}

struct MeetingStatus: Equatable {
    var offer: MeetingOffer?
    var waiting: MeetingEndpoint?
    var active: MeetingEndpoint?
    var microphoneOnly = false
    var soundStopped = false
    var episode: UUID?
    var previous: MeetingReview?
    var notice: MeetingNotice?

    var inCall: Bool { active != nil || waiting != nil }

    var caption: String? {
        if let active {
            if soundStopped { return active.app.displayName + " · Call sound stopped" }
            if microphoneOnly { return active.app.displayName + " · Microphone notes" }
            return active.app.displayName
                + (active.app == .meet ? " · Recording all browser sound" : " · Meeting notes")
        }
        if let waiting { return "Waiting for \(waiting.app.displayName)" }
        return notice?.rawValue
    }
}

@MainActor
@Observable
final class MeetingController {
    private enum Sound {
        case off, on, refused, lost

        var gaveUp: Bool { self == .refused || self == .lost }
    }

    private enum SoundEnd: String {
        case over, unclear, late, paused, stopped, settings, refused
    }

    nonisolated private static let logger = Logger(
        subsystem: "io.github.harsha0912.recall",
        category: "audio"
    )
    static let longestEnding: Duration = .seconds(5)
    static let longestSoundWait: TimeInterval = 3

    private struct Loss {
        let range: ClosedRange<Date>
        let least: TimeInterval

        func affects(_ call: ClosedRange<Date>) -> Bool {
            range.overlaps(call) && range.clamped(to: call).length >= least
        }
    }

    struct Check {
        let id = UUID()
        let revision: UUID
        let enabled: Set<MeetingApp>
        let started: ContinuousClock.Instant
    }

    private(set) var preferences: [MeetingApp: MeetingPreference]
    private(set) var status = MeetingStatus()
    private(set) var monitoring = false
    private(set) var incompleteReviews: Set<UUID> = []
    var configured: Bool { !enabled.isEmpty }
    static let updateWaitsForSaving: Duration = .seconds(180)
    var savingCallEnd: Bool {
        savingEnd.map { clock() - $0.since < Self.updateWaitsForSaving } ?? false
    }
    var onStatus: (MeetingStatus) -> Void = { _ in }
    private let eligible: () -> Bool
    private let micAvailable: () -> Bool
    private let micTurnedOff: () -> Bool
    private let access: () -> @Sendable () -> MeetingAccess?
    private let save: (MeetingApp, MeetingPreference) -> Void
    private let addsSound: (MeetingEndpoint) -> Bool
    private let leavesOutSound: (MeetingEndpoint) -> Bool
    private let renew: (MeetingEndpoint, Bool) -> Bool
    private let waitUnclear: (MeetingEndpoint) -> Bool
    private let endAudio: () -> Void
    private let finishAudio: ((@escaping @Sendable (Bool) -> Void) -> () -> Void)?
    private let finishMicrophone: ((Date, Date, @escaping @Sendable (Bool) -> Void) -> () -> Void)?
    private let microphoneGap: () -> ClosedRange<Date>?
    private let now: () -> Date
    private let clock: () -> ContinuousClock.Instant
    private let isMessageOpen: () -> Bool
    private let schedulesChecks: Bool
    private let log: (String) -> Void
    private var consent = MeetingConsent()
    private var revision = UUID()
    private var outstanding: Check?
    private var abandoned: UUID?
    private var lastSignal: ContinuousClock.Instant?
    private var offerSince: ContinuousClock.Instant?
    private var confirmedOffer: UUID?
    private var closedCards: [UUID: MeetingEndpoint] = [:]
    private var waitingSince: ContinuousClock.Instant?
    private var start: Date?
    private var lastSeen: Date?
    private var soundEnd = SoundEnd.refused
    private var doubt: MeetingDoubt?
    private var confirmedAt: ContinuousClock.Instant?
    private var waitedFor: MeetingDoubt?
    private var sound = Sound.off {
        didSet {
            guard oldValue == .on, sound != .on else { return }
            let why = soundEnd == .unclear ? doubt.map { "; \($0.rawValue)" } ?? "" : ""
            log("call sound ended: \(soundEnd.rawValue)\(why)")
        }
    }
    private var hiddenCall: MeetingEndpoint?
    private var endedSound: (id: UUID, at: ContinuousClock.Instant, lastSeen: Date?, saved: Bool)?
    private var soundCameLate = false
    private var knownCall: Int?
    private var soundWasOffered = true
    private var loop: Task<Void, Never>?
    private var closed = false
    private var losses: [Loss] = []
    private static let mostLosses = 256
    private var reviewsMissingSound: Set<UUID> = []
    private var savingEnd:
        (
            id: UUID, app: MeetingApp, since: ContinuousClock.Instant, episode: UUID?,
            withdraw: () -> Void
        )?

    init(
        preferences: [MeetingApp: MeetingPreference],
        eligible: @escaping () -> Bool,
        micAvailable: @escaping () -> Bool = { true },
        micTurnedOff: @escaping () -> Bool = { false },
        access: @escaping () -> @Sendable () -> MeetingAccess? = { { nil } },
        save: @escaping (MeetingApp, MeetingPreference) -> Void,
        addsSound: @escaping (MeetingEndpoint) -> Bool = { _ in true },
        leavesOutSound: @escaping (MeetingEndpoint) -> Bool = { _ in false },
        renew: @escaping (MeetingEndpoint, Bool) -> Bool,
        waitUnclear: @escaping (MeetingEndpoint) -> Bool = { _ in false },
        endAudio: @escaping () -> Void,
        finishAudio: ((@escaping @Sendable (Bool) -> Void) -> () -> Void)? = nil,
        finishMicrophone: ((Date, Date, @escaping @Sendable (Bool) -> Void) -> () -> Void)? = nil,
        microphoneGap: @escaping () -> ClosedRange<Date>? = { nil },
        now: @escaping () -> Date = Date.init,
        clock: @escaping () -> ContinuousClock.Instant = { .now },
        isMessageOpen: @escaping () -> Bool = { NSApp?.modalWindow != nil },
        schedulesChecks: Bool = true,
        log: @escaping (String) -> Void = { line in
            MeetingController.logger.log("\(line, privacy: .public)")
        }
    ) {
        self.preferences = preferences.filter { !$0.key.asksEveryTime || $0.value == .ask }
        self.eligible = eligible
        self.micAvailable = micAvailable
        self.micTurnedOff = micTurnedOff
        self.access = access
        self.save = save
        self.addsSound = addsSound
        self.leavesOutSound = leavesOutSound
        self.renew = renew
        self.waitUnclear = waitUnclear
        self.endAudio = endAudio
        self.finishAudio = finishAudio
        self.finishMicrophone = finishMicrophone
        self.microphoneGap = microphoneGap
        self.now = now
        self.clock = clock
        self.isMessageOpen = isMessageOpen
        self.schedulesChecks = schedulesChecks
        self.log = log
    }

    private var enabled: Set<MeetingApp> {
        Set(preferences.compactMap { $0.value == .off ? nil : $0.key })
    }

    func set(_ preference: MeetingPreference, for app: MeetingApp) {
        guard !closed, !app.asksEveryTime || preference != .always,
            (preferences[app] ?? .off) != preference
        else { return }
        let current = consent.active ?? consent.waiting ?? consent.prompt
        let promote = preferences[app] == .ask && preference == .always
        revision = UUID()
        preferences[app] = preference
        if savingEnd?.app == app, !promote { withdrawEnd() }
        if current?.app == app {
            if promote {
                if let pending = consent.prompt { consent.accept(pending) }
                reconcile(fresh: false)
            } else {
                soundEnd = .settings
                interrupt()
            }
        }
        save(app, preference)
        refresh()
    }

    func updateWait(
        callMode: Bool,
        onCall: @autoclosure () -> Bool,
        backupRemoval: Bool,
        libraryOpen: Bool,
        libraryFailed: Bool,
        workIdle: @autoclosure () -> Bool
    ) -> UpdateWait? {
        UpdateWait.app(
            callMode: callMode || status.inCall,
            onCall: onCall(),
            savingCall: savingCallEnd,
            backupRemoval: backupRemoval,
            libraryOpen: libraryOpen,
            libraryFailed: libraryFailed,
            workIdle: workIdle()
        )
    }

    func refresh() {
        guard !closed, !enabled.isEmpty, eligible() else {
            monitoring = false
            if loop != nil || status.offer != nil || status.inCall || consent.waiting != nil {
                suspend()
            }
            return
        }
        monitoring = true
        guard schedulesChecks, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.sample()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func sample() {
        guard let check = beginCheck() else { return }
        let access = access()
        let read = Task.detached(priority: .utility) {
            var doubt: MeetingDoubt?
            let signal = MeetingSignalReader(access: access).read(enabled: check.enabled) {
                doubt = $0
            }
            return (signal, doubt)
        }
        Task { [weak self] in
            let (signal, doubt) = await read.value
            self?.complete(check, signal: signal, doubt: doubt)
        }
    }

    func beginCheck() -> Check? {
        let apps = enabled
        guard !closed, !apps.isEmpty, eligible() else {
            suspend()
            return nil
        }
        let instant = clock()
        if let outstanding, outstanding.revision == revision, sound == .on,
            instant - outstanding.started >= .seconds(1),
            !waits(after: outstanding, because: .slow, at: instant), let confirmedAt,
            instant - confirmedAt >= AudioRecorder.longestUnclearCall
        {
            soundEnd = .late
            abandoned = outstanding.id
            revision = UUID()
            lastSignal = nil
            consent.observe(.uncertain, preferences: preferences)
            reconcile(fresh: false, callEnded: true)
        }
        if let lastSignal, instant - lastSignal >= .milliseconds(2400) {
            soundEnd = .late
            interrupt(lapsing: true, keepsEnd: sound != .on)
        }
        if offerSince != nil, isMessageOpen() { offerSince = instant }
        if let offered = status.offer, let offerSince, instant - offerSince >= .seconds(25) {
            if consent.confirmed {
                consent.decline(offered.endpoint)
            } else {
                consent.lapse()
            }
            revision = UUID()
            reconcile(fresh: false)
        }
        if let waitingSince, instant - waitingSince >= .seconds(120) {
            interrupt(notice: .notConfirmed, lapsing: true)
        }
        guard outstanding == nil else { return nil }
        let check = Check(revision: revision, enabled: apps, started: instant)
        outstanding = check
        return check
    }

    func complete(_ check: Check, signal: MeetingSignal, doubt: MeetingDoubt? = nil) {
        guard outstanding?.id == check.id else { return }
        outstanding = nil
        guard !closed else { return }
        guard eligible() else { suspend(); return }
        guard abandoned != check.id else { return }
        let instant = clock()
        let isStale = lastSignal.map { instant - $0 >= .milliseconds(2400) } == true
        let isSlow = instant - check.started >= .seconds(1)
        if isStale || (isSlow && sound != .on) {
            soundEnd = .late
            interrupt(lapsing: true, keepsEnd: sound != .on)
            return
        }
        if let waitingSince, instant - waitingSince >= .seconds(120) {
            interrupt(notice: .notConfirmed, lapsing: true)
            return
        }
        let seen = sameCall(signal)
        let isStillOn = seen == consent.active.map { .confirmed($0) }
        let doubt = isSlow && isStillOn ? .slow : doubt
        if seen == .uncertain || (isSlow && isStillOn), let doubt, doubt.mayPass,
            waits(after: check, because: doubt, at: instant)
        {
            return
        }
        let settled = sound.gaveUp && isStillOn
        var signal = isSlow ? .uncertain : settled ? seen.unconfirmed : seen
        if case .possible(let endpoint) = signal, endpoint.app == .meet,
            endpoint != consent.active
        {
            signal = .uncertain
        }
        soundEnd =
            switch signal {
            case _ where isSlow: .late
            case .none: .over
            case .confirmed(let endpoint) where endpoint == consent.active: .refused
            case .possible(let endpoint)
            where endpoint.app == .meet && endpoint == consent.active: .refused
            default: .unclear
            }
        self.doubt =
            switch signal {
            case .uncertain: doubt
            case .possible: .missingSign
            case .none, .confirmed: .otherCall
            }
        if case .possible(let endpoint) = signal, endpoint.app == .meet, sound == .off {
            sound = .refused
            hiddenCall = endpoint
        }
        if case .possible(let endpoint) = signal, endpoint == consent.current,
            endpoint.app.asksEveryTime, consent.confirmed
        {
            if sound != .off { consent.giveUpSound() }
            if micAvailable() {
                consent.continueUnconfirmed()
                if sound == .on { stopSound(of: endpoint) }
            }
        }
        if check.revision != revision {
            guard let expected = consent.active ?? consent.waiting ?? consent.prompt else { return }
            switch signal {
            case .confirmed(let endpoint) where endpoint == expected:
                return
            case .possible(let endpoint) where endpoint == expected:
                if needsMicrophone(endpoint) {
                    interrupt(notice: .microphone, lapsing: true)
                    return
                }
                consent.observe(signal, preferences: preferences)
                reconcile(fresh: false)
            case .none:
                consent.observe(.none, preferences: preferences)
                reconcile(fresh: false, callEnded: true)
                closedCards = [:]
            default:
                interrupt(lapsing: signal == .uncertain)
            }
            return
        }
        switch signal {
        case .possible(let endpoint) where needsMicrophone(endpoint):
            interrupt(notice: .microphone, lapsing: true)
            return
        case .confirmed(let endpoint)
        where endpoint == consent.active && leavesOutSound(endpoint) && needsMicrophone(endpoint):
            interrupt(notice: .microphone, lapsing: true)
            return
        default: break
        }
        lastSignal = instant
        consent.observe(signal, preferences: preferences)
        reconcile(fresh: true, callEnded: true)
        if let offer = status.offer, consent.confirmed, confirmedOffer != offer.id {
            confirmedOffer = offer.id
            offerSince = instant
        }
        if signal == .none { closedCards = [:] }
    }

    private func waits(
        after check: Check,
        because doubt: MeetingDoubt,
        at instant: ContinuousClock.Instant
    ) -> Bool {
        guard sound == .on, check.revision == revision,
            let active = consent.active, active == status.active, active.app != .meet,
            let confirmedAt,
            instant - confirmedAt < AudioRecorder.longestUnclearCall, waitUnclear(active)
        else { return false }
        waitedFor = doubt
        lastSignal = instant
        return true
    }

    private func sameCall(_ signal: MeetingSignal) -> MeetingSignal {
        if signal == .none { knownCall = nil }
        guard case .confirmed(let endpoint) = signal, endpoint.app == .zoom,
            let call = endpoint.call
        else {
            return signal
        }
        let isAnother = knownCall.map { $0 != call } == true && !sound.gaveUp
        knownCall = call
        return isAnother
            ? .none : .confirmed(MeetingEndpoint(app: endpoint.app, pid: endpoint.pid))
    }

    private func mayKeepEnd(of endpoint: MeetingEndpoint) -> Bool {
        endpoint.app != .meet || addsSound(endpoint)
    }

    private func stopSound(of endpoint: MeetingEndpoint) {
        sound = .lost
        guard let finishAudio, mayKeepEnd(of: endpoint) else {
            endAudio()
            return
        }
        let id = UUID()
        endedSound = (id, clock(), lastSeen, false)
        save(id, of: endpoint.app, with: finishAudio)
    }

    private func needsMicrophone(_ endpoint: MeetingEndpoint) -> Bool {
        endpoint.app.asksEveryTime && sound != .on && !consent.isSuppressed(endpoint)
            && !micAvailable()
    }

    private func lacksMicrophone(_ offer: MeetingOffer) -> Bool {
        !offer.addsSound && micTurnedOff() && needsMicrophone(offer.endpoint)
    }

    private func promisesTooMuch(_ offer: MeetingOffer) -> Bool {
        offer.addsSound && leavesOutSound(offer.endpoint)
    }

    func respond(to offer: MeetingOffer, accept: Bool) {
        guard !closed else { return }
        guard status.offer == offer, consent.prompt == offer.endpoint else {
            if !accept { refuse(closedCard: offer.id) }
            return
        }
        let available = eligible()
        guard available, let lastSignal, clock() - lastSignal < .milliseconds(2400),
            let offerSince, clock() - offerSince < .seconds(25), accept
        else {
            if available, accept {
                consent.lapse()
            } else {
                consent.decline(offer.endpoint)
            }
            revision = UUID()
            reconcile(fresh: false)
            return
        }
        revision = UUID()
        soundWasOffered = offer.addsSound
        consent.accept(offer.endpoint)
        reconcile(fresh: false)
    }

    func stop(_ episode: UUID) {
        let notes = consent.active ?? consent.waiting
        guard status.episode == episode || (notes != nil && notes == closedCards[episode]) else {
            if savingEnd?.episode == episode { withdrawEnd() }
            refuse(closedCard: episode)
            return
        }
        soundEnd = .stopped
        interrupt()
    }

    private func refuse(closedCard: UUID) {
        guard !closed, let endpoint = closedCards[closedCard] else { return }
        revision = UUID()
        consent.refuseOffers(for: endpoint)
        reconcile(fresh: false)
    }

    func suspend(forget: Bool = false) {
        monitoring = false
        loop?.cancel()
        loop = nil
        soundEnd = .paused
        interrupt(forget: forget)
    }

    func shutdown() {
        closed = true
        suspend(forget: true)
    }

    private func withdrawEnd() {
        savingEnd?.withdraw()
        savingEnd = nil
    }

    private func interrupt(
        notice: MeetingNotice? = nil,
        forget: Bool = false,
        lapsing: Bool = false,
        keepsEnd: Bool = false
    ) {
        if !keepsEnd { withdrawEnd() }
        revision = UUID()
        lastSignal = nil
        if lapsing {
            consent.lapse()
        } else {
            consent.interrupt()
        }
        reconcile(fresh: false, notice: notice, forget: forget)
    }

    func audioLost(_ range: ClosedRange<Date>) { lose(Loss(range: range, least: 0)) }

    func microphoneMissed(_ range: ClosedRange<Date>) {
        lose(Loss(range: range, least: AudioRecorder.shortestMicrophoneGap))
    }

    private func lose(_ loss: Loss) {
        losses = losses.suffix(Self.mostLosses - 1) + [loss]
        if let review = status.previous { markLostSound(in: review) }
    }

    private func markLostSound(in review: MeetingReview) {
        guard losses.contains(where: { $0.affects(review.start...review.end) }) else { return }
        reviewsMissingSound.insert(review.id)
        incompleteReviews.insert(review.id)
    }

    private func finishCall(_ review: MeetingReview?, of endpoint: MeetingEndpoint) {
        let finish: (@escaping @Sendable (Bool) -> Void) -> () -> Void
        switch sound {
        case .on:
            guard let finishAudio, mayKeepEnd(of: endpoint) else {
                endAudio()
                return
            }
            finish = finishAudio
        case .off, .refused:
            guard let finishMicrophone, let review, let noticed = review.noticed else { return }
            finish = { finishMicrophone(review.start, noticed, $0) }
        case .lost: return
        }
        save(soundCameLate ? nil : review?.id, of: endpoint.app, with: finish)
    }

    private func save(
        _ review: UUID?,
        of app: MeetingApp,
        with finish: (@escaping @Sendable (Bool) -> Void) -> () -> Void
    ) {
        let id = UUID()
        let withdraw = finish { [weak self] complete in
            Task { @MainActor in
                guard let self else { return }
                if self.savingEnd?.id == id { self.savingEnd = nil }
                guard let review else { return }
                if self.endedSound?.id == review {
                    self.endedSound?.saved = complete
                } else if complete, !self.reviewsMissingSound.contains(review) {
                    self.incompleteReviews.remove(review)
                } else if self.status.previous?.id == review {
                    self.incompleteReviews.insert(review)
                }
            }
        }
        savingEnd = (id, app, clock(), status.episode, withdraw)
    }

    private func reconcile(
        fresh: Bool,
        notice: MeetingNotice? = nil,
        forget: Bool = false,
        callEnded: Bool = false
    ) {
        var next = status
        let instant = clock()
        let date = now()
        func finishActive(callEnded: Bool) {
            guard let active = next.active else { return }
            let ending = endedSound.flatMap {
                callEnded && instant - $0.at <= Self.longestEnding ? $0 : nil
            }
            var review: MeetingReview?
            if let start, let end = ending?.lastSeen ?? lastSeen, end > start, end <= date {
                let ended = MeetingReview(
                    id: (soundCameLate ? nil : ending?.id) ?? UUID(),
                    app: active.app,
                    start: start,
                    end: end,
                    noticed: sound == .off || sound == .refused ? date : nil,
                    microphoneOnly: sound == .off || sound == .refused,
                    soundLost: sound == .lost && ending == nil,
                    soundCameLate: soundCameLate
                )
                next.previous = ended
                review = ended
                if let gap = microphoneGap() { microphoneMissed(gap) }
                markLostSound(in: ended)
            }
            if let review, soundCameLate || ending?.saved != true {
                incompleteReviews.insert(review.id)
            }
            endedSound = nil
            if callEnded {
                finishCall(review, of: active)
            } else if sound == .on {
                endAudio()
            }
            start = nil
            lastSeen = nil
            sound = .off
            waitedFor = nil
            soundCameLate = false
            next.active = nil
            next.microphoneOnly = false
            next.soundStopped = false
        }
        if next.active != consent.active { finishActive(callEnded: callEnded) }
        if let call = hiddenCall, call != consent.active {
            hiddenCall = nil
            sound = .off
        }
        if forget {
            incompleteReviews = []
            losses = []
            reviewsMissingSound = []
            next.previous = nil
            next.notice = nil
        }
        if next.offer?.endpoint != consent.prompt || next.offer.map(lacksMicrophone) == true
            || next.offer.map(promisesTooMuch) == true
        {
            next.offer = consent.prompt.flatMap {
                if needsMicrophone($0), !addsSound($0) { return nil }
                return MeetingOffer(
                    id: UUID(),
                    endpoint: $0,
                    addsSound: !$0.app.asksEveryTime || addsSound($0),
                    privateWindowsLeftOut: leavesOutSound($0)
                )
            }
            offerSince = next.offer == nil ? nil : instant
        }
        if let notice { next.notice = notice }
        if next.offer != nil || enabled.isEmpty { next.notice = nil }
        if let endpoint = consent.active, fresh {
            let continuing = next.active == endpoint
            let wantsSound =
                !endpoint.app.asksEveryTime || (consent.confirmed && !sound.gaveUp)
            let wasHeard = sound == .on
            let mayStart = !endpoint.app.asksEveryTime || soundWasOffered
            let heard = wantsSound && mayStart && renew(endpoint, wasHeard)
            if heard {
                if let waitedFor {
                    log("call sound kept through an unclear moment; \(waitedFor.rawValue)")
                }
                waitedFor = nil
                confirmedAt = instant
                if !wasHeard, let start, date.timeIntervalSince(start) > Self.longestSoundWait {
                    soundCameLate = true
                }
                sound = .on
            }
            if wantsSound, !heard, endpoint.app.asksEveryTime, micAvailable() {
                sound = wasHeard ? .lost : .refused
                if wasHeard || !leavesOutSound(endpoint) { consent.giveUpSound() }
                consent.continueUnconfirmed()
                endAudio()
            }
            if wantsSound, !heard, !sound.gaveUp {
                if continuing { finishActive(callEnded: false) }
                if !continuing || !wasHeard { endAudio() }
                revision = UUID()
                lastSignal = nil
                consent.interrupt()
                next.notice = .audioStopped
            } else {
                if !continuing { start = date }
                lastSeen = now()
                next.active = endpoint
                next.microphoneOnly = !heard
                next.soundStopped = sound == .lost
                next.notice = nil
            }
        }
        let pending = consent.waiting ?? (next.active == nil ? consent.active : nil)
        next.waiting = pending.flatMap { preferences[$0.app] == .ask ? $0 : nil }
        if next.waiting != status.waiting { waitingSince = next.waiting == nil ? nil : instant }
        if next.inCall {
            if !status.inCall || (status.active ?? status.waiting) != (next.active ?? next.waiting)
            {
                next.episode = UUID()
            }
        } else {
            next.episode = nil
        }
        if let offer = status.offer, offer != next.offer {
            closedCards[offer.id] = offer.endpoint
        }
        if let episode = status.episode, episode != next.episode {
            closedCards[episode] = status.active ?? status.waiting
        }
        if next != status {
            status = next
            onStatus(next)
        }
    }
}

extension ClosedRange<Date> {
    fileprivate var length: TimeInterval { upperBound.timeIntervalSince(lowerBound) }
}
