import Foundation
import RecallCore
import RecallScreen
import RecallStorage

public final class CapturePipeline {
    private let store: MomentStore
    private let provider: any ScreenSnapshotProvider
    private let list: LiveExclusions
    private let redactor: Redactor
    public let ocr: OCRFallback?
    public var readsPixels = true
    var maySave: () -> Bool = { true }
    var isAway: () -> Bool = { false }
    var discards: () -> Int = { 0 }
    var changes = SwitchChanges.none
    private var stampAtRead: SwitchStamp?
    private var answeredDiscards = 0
    private let shortestUpdateGap: TimeInterval
    private let clock: () -> Date
    private var lastReadAt: Date?
    private var isRecallInFront = false
    private var heldBase: Moment?
    private var changeDetector = ChangeDetector()
    private var lastSaved: LastSaved?
    private var lastSecrets: WindowSecrets?
    private var pendingSecrets: WindowSecrets?

    private static let minimumCarriedLength = 8

    private struct Window: Equatable {
        let app: String
        let title: String
        let url: String?
    }

    private typealias WindowSecrets = (window: Window, secrets: [Redactor.Secret])

    private typealias LastSaved = (
        moment: Moment, snapshot: ScreenSnapshot, screen: String, onlyNewLines: Bool,
        earlierParts: [Moment]
    )

    public init(
        provider: any ScreenSnapshotProvider,
        store: MomentStore,
        live: LiveExclusions,
        redactor: Redactor = Redactor(),
        ocr: OCRFallback? = nil,
        shortestUpdateGap: TimeInterval = 0,
        clock: @escaping () -> Date = Date.init
    ) {
        self.clock = clock
        self.provider = provider
        self.store = store
        list = live
        self.redactor = redactor
        self.ocr = ocr
        self.shortestUpdateGap = shortestUpdateGap
    }

    public convenience init(
        provider: any ScreenSnapshotProvider,
        store: MomentStore,
        exclusions: ExclusionList,
        redactor: Redactor = Redactor(),
        ocr: OCRFallback? = nil,
        shortestUpdateGap: TimeInterval = 0,
        clock: @escaping () -> Date = Date.init
    ) {
        self.init(
            provider: provider,
            store: store,
            live: LiveExclusions(exclusions),
            redactor: redactor,
            ocr: ocr,
            shortestUpdateGap: shortestUpdateGap,
            clock: clock
        )
    }

    private var mayKeepRead: Bool { maySave() && changes.stamp() == stampAtRead }

    private var isDiscarded: Bool { discards() != answeredDiscards }

    @discardableResult
    public func captureOnce() throws -> CaptureOutcome {
        if isDiscarded { forgetLastSaved() }
        if let last = lastSaved, (try? store.contains(id: last.moment.id)) == false {
            resetMerge()
        }
        stampAtRead = changes.stamp()
        guard maySave() else {
            stopLooking()
            return .nothingOnScreen
        }
        lastReadAt = nil
        isRecallInFront = false
        let outcome: CaptureOutcome
        do {
            outcome = try readOnce()
        } catch is CancellationError {
            pendingSecrets = nil
            ocr?.leaveWindow()
            provider.forgetLastRead()
            if maySave() { couldNotSee() } else { stopLooking() }
            return .nothingOnScreen
        } catch {
            couldNotSee()
            couldNotLook()
            throw error
        }
        let time = lastReadAt ?? clock()
        noteSavedPages(outcome, at: time)
        switch outcome {
        case .saved, .updated, .held, .unchanged:
            if let last = lastSaved { store.frontPages.saw(last.moment.id, at: time) }
        case .nothingOnScreen where !maySave():
            stopLooking()
        case .nothingOnScreen where !isRecallInFront:
            store.frontPages.couldNotSee(at: time)
        case .nothingOnScreen, .excluded:
            store.frontPages.saw(nil, at: time)
        }
        return outcome
    }

    private func noteSavedPages(_ outcome: CaptureOutcome, at time: Date) {
        switch outcome {
        case .held: store.savedPages.held(since: savedPageEnd)
        case .nothingOnScreen where !maySave() || !isRecallInFront: break
        case .unchanged where lastSaved == nil: break
        case .saved, .updated, .unchanged:
            store.savedPages.looked(at: time, onSavedPage: true)
        case .excluded, .nothingOnScreen:
            store.savedPages.looked(at: time, onSavedPage: false)
        }
    }

    private var savedPageEnd: Date? {
        (heldBase ?? lastSaved?.moment).map { $0.updatedAt ?? $0.timestamp }
    }

    private func save(_ moment: Moment) throws {
        try store.saving(if: { mayKeepRead && !isDiscarded }) { try store.insert(moment) }
    }

    func startLooking() {
        store.savedPages.startedLooking(at: clock())
    }

    func couldNotLook() {
        store.savedPages.lost()
    }

    func leaveFrontPage() {
        store.frontPages.stoppedLooking(at: clock())
    }

    func stopLooking() {
        leaveFrontPage()
        store.savedPages.stoppedLooking(at: clock())
    }

    func couldNotSee() {
        store.frontPages.couldNotSee(at: clock())
    }

    func expectReads(every interval: TimeInterval) {
        store.frontPages.expectReads(every: interval)
    }

    private func readOnce() throws -> CaptureOutcome {
        let next: ScreenSnapshot?
        do {
            next = try provider.snapshot()
        } catch {
            try finishHeld()
            throw error
        }
        guard !isAway() else {
            ocr?.leaveWindow()
            provider.forgetLastRead()
            try finishHeld()
            store.savedPages.dropped(at: clock())
            return .nothingOnScreen
        }
        lastReadAt = next?.capturedAt
        isRecallInFront =
            next.map { AccessibilityReader.isRecall(bundleID: $0.bundleID) }
            ?? provider.isRecallInFront
        guard var snapshot = next, !AccessibilityReader.isRecall(bundleID: snapshot.bundleID) else {
            ocr?.leaveWindow()
            try finishHeld()
            return .nothingOnScreen
        }
        if let reason = ScreenPrivacy.reason(
            bundleID: snapshot.bundleID,
            windowTitle: snapshot.windowTitle,
            url: snapshot.url,
            exclusions: list.current,
            isBrowser: snapshot.isBrowser
        ) {
            ocr?.leaveWindow()
            try finishHeld()
            return .excluded(reason)
        }
        var source = Moment.Source.accessibility
        if !readsPixels {
            ocr?.reset()
        } else if let text = ocr?.text(for: snapshot) {
            snapshot.text = text
            source = .ocr
        }
        if snapshot.text.isEmpty && snapshot.windowTitle.isEmpty {
            try finishHeld()
            return .nothingOnScreen
        }
        let fingerprint = self.fingerprint(of: snapshot)
        guard mayKeepRead else {
            ocr?.leaveWindow()
            provider.forgetLastRead()
            return .nothingOnScreen
        }
        guard fingerprint != changeDetector.lastFingerprint else {
            guard let base = heldBase else { return .unchanged }
            if withinGap(snapshot, since: base) { return .held }
            return try flushHeld().map(CaptureOutcome.updated) ?? .unchanged
        }

        snapshot.text.makeContiguousUTF8()
        let carried = carriedSecrets(in: snapshot)
        let shared = carried.filter { $0.text.count >= Self.minimumCarriedLength }
        let redacted = redactor.redactCollectingSecrets(snapshot.text, carrying: shared)
        let short = carried.filter { $0.text.count < Self.minimumCarriedLength }
        let safe =
            short.isEmpty ? redacted.text : PasswordLines.maskStandalone(short, in: redacted.text)
        var moment = redactedMoment(
            from: snapshot,
            source: source,
            redacted: safe,
            carrying: shared
        )
        if !short.isEmpty && moment.text != safe {
            moment.text = PasswordLines.maskStandalone(short, in: moment.text)
        }
        let found = redacted.secrets.flatMap(Self.withBeginning).flatMap(Self.lines(of:))
        pendingSecrets = (Self.window(of: snapshot), found + carried.filter { !found.contains($0) })
        guard mayKeepRead else {
            pendingSecrets = nil
            ocr?.leaveWindow()
            provider.forgetLastRead()
            return .nothingOnScreen
        }
        guard let last = lastSaved, last.moment.source == source,
            let kind = MomentMerge.kind(
                lastSaved: last.snapshot,
                lastSavedAt: last.moment.updatedAt ?? last.moment.timestamp,
                next: snapshot
            )
        else {
            try flushHeld()
            if let outcome = try saveNewLines(of: moment, from: snapshot, fingerprint: fingerprint)
            {
                return outcome
            }
            try save(moment)
            remember(moment, from: snapshot, fingerprint: fingerprint, onlyNewLines: false)
            return .saved(moment)
        }

        let grown = merged(moment, into: last, kind: kind)
        let fits =
            grown.text.utf8.count <= MomentMerge.maximumMergedCharacters
            || (kind == .grown && grown.text == moment.text)
            || grown.text.count <= MomentMerge.maximumMergedCharacters
        let seen = [last.moment.text, last.screen]
        let added = fits ? "" : MomentMerge.newLines(in: moment.text, besides: seen)
        if fits || added.isEmpty {
            let base = heldBase ?? last.moment
            let hold = kind == .grown && withinGap(snapshot, since: base)
            if hold {
                heldBase = base
            } else {
                guard try persist(grown, if: { mayKeepRead }) else { return .unchanged }
            }
            remember(
                grown,
                from: snapshot,
                fingerprint: fingerprint,
                screen: moment.text,
                onlyNewLines: last.onlyNewLines,
                earlierParts: last.earlierParts
            )
            return hold ? .held : .updated(grown)
        }

        var rest = moment
        rest.text = added
        try flushHeld()
        try save(rest)
        remember(
            rest,
            from: snapshot,
            fingerprint: fingerprint,
            screen: moment.text,
            onlyNewLines: true,
            earlierParts: notePart(rest, after: last, on: moment.text)
        )
        return .saved(rest)
    }

    private func saveNewLines(
        of moment: Moment,
        from snapshot: ScreenSnapshot,
        fingerprint: String
    ) throws -> CaptureOutcome? {
        guard let last = lastSaved, last.moment.source == moment.source,
            snapshot.isNewestPart, last.snapshot.isNewestPart,
            Self.window(of: last.snapshot) == Self.window(of: snapshot),
            MomentMerge.sharesMostLines(old: last.snapshot.text, new: snapshot.text)
        else { return nil }
        let added = MomentMerge.newLines(in: moment.text, besides: [last.moment.text, last.screen])
        var rest = added.isEmpty ? last.moment : moment
        if !added.isEmpty {
            rest.text = added
            try save(rest)
        }
        remember(
            rest,
            from: snapshot,
            fingerprint: fingerprint,
            screen: moment.text,
            onlyNewLines: !added.isEmpty || last.onlyNewLines,
            earlierParts: added.isEmpty
                ? last.earlierParts : notePart(rest, after: last, on: moment.text)
        )
        return added.isEmpty ? .unchanged : .saved(rest)
    }

    private func notePart(_ part: Moment, after last: LastSaved, on screen: String) -> [Moment] {
        let shown = MomentMerge.mostlyShown(last.earlierParts + [last.moment], on: screen)
        store.frontPages.note(
            part: part.id,
            after: last.moment.id,
            stillShown: shown.map(\.id)
        )
        return shown
    }

    private func fingerprint(of snapshot: ScreenSnapshot) -> String {
        if let last = lastSaved, let known = changeDetector.lastFingerprint,
            ChangeDetector.isIdentical(last.snapshot, snapshot)
        {
            return known
        }
        return ChangeDetector.fingerprint(of: snapshot)
    }

    private func withinGap(_ snapshot: ScreenSnapshot, since base: Moment) -> Bool {
        let elapsed = snapshot.capturedAt.timeIntervalSince(base.updatedAt ?? base.timestamp)
        return elapsed >= 0 && elapsed < shortestUpdateGap
    }

    func finishHeld() throws {
        if isDiscarded { forgetLastSaved() }
        guard heldBase != nil else { return }
        if try flushHeld() != nil { resetMerge() }
    }

    @discardableResult
    private func flushHeld() throws -> Moment? {
        guard heldBase != nil, let moment = lastSaved?.moment else { return nil }
        return try persist(moment) ? moment : nil
    }

    private func persist(
        _ moment: Moment,
        if isAllowed: () -> Bool = { true }
    ) throws -> Bool {
        let end = savedPageEnd
        do {
            let saved = try store.saving(if: { isAllowed() && !isDiscarded }) {
                try store.update(moment, replacing: heldBase ?? lastSaved?.moment)
            }
            heldBase = nil
            if saved {
                store.savedPages.savedHeld()
            } else {
                store.savedPages.forgotHeld(at: clock())
                resetMerge()
            }
            return saved
        } catch let error where heldBase != nil && BusyRetry.isBusy(error) {
            throw error
        } catch let error where error is CancellationError && !isDiscarded {
            throw error
        } catch {
            heldBase = nil
            store.savedPages.held(since: end)
            resetMerge()
            throw error
        }
    }

    private func merged(
        _ moment: Moment,
        into last: LastSaved,
        kind: MomentMerge.Kind
    ) -> Moment {
        var grown = moment
        if last.onlyNewLines {
            grown.text = MomentMerge.extend(
                last.moment.text,
                from: last.screen,
                to: moment.text,
                grown: kind == .grown
            )
        } else if kind == .scrolled {
            grown.text = MomentMerge.carry(last.moment.text, into: moment.text)
        } else {
            grown.text = MomentMerge.carry(last.moment.text, into: moment.text, except: last.screen)
        }
        grown.id = last.moment.id
        grown.timestamp = last.moment.timestamp
        grown.updatedAt = moment.timestamp
        return grown
    }

    private func remember(
        _ moment: Moment,
        from snapshot: ScreenSnapshot,
        fingerprint: String,
        screen: String? = nil,
        onlyNewLines: Bool,
        earlierParts: [Moment] = []
    ) {
        lastSecrets = pendingSecrets
        pendingSecrets = nil
        changeDetector = ChangeDetector(lastFingerprint: fingerprint)
        lastSaved = (moment, snapshot, screen ?? moment.text, onlyNewLines, earlierParts)
    }

    private func carriedSecrets(in snapshot: ScreenSnapshot) -> [Redactor.Secret] {
        let window = Self.window(of: snapshot)
        var carried: [Redactor.Secret] = []
        var passwords = PasswordLines()
        for case let prior? in [lastSecrets, pendingSecrets] {
            let sameWindow = prior.window == window
            guard
                sameWindow
                    || (!window.app.isEmpty && prior.window.app == window.app
                        && prior.window.url == window.url)
            else { continue }
            for secret in prior.secrets {
                passwords.remember(secret, sameTitle: sameWindow)
                if sameWindow && secret.text.count >= Self.minimumCarriedLength
                    && snapshot.text.contains(secret.text)
                    && !carried.contains(secret)
                {
                    carried.append(secret)
                }
            }
        }
        for secret in passwords.additionalMasks(in: snapshot.text) where !carried.contains(secret) {
            carried.append(secret)
        }
        return carried
    }

    private static func window(of snapshot: ScreenSnapshot) -> Window {
        Window(app: snapshot.bundleID, title: snapshot.windowTitle, url: snapshot.url)
    }

    private static func withBeginning(_ secret: Redactor.Secret) -> [Redactor.Secret] {
        let scalars = secret.text.unicodeScalars
        let isQuoted = scalars.first == "\"" || scalars.first == "'"
        let count = isQuoted ? 257 : 64
        guard secret.mask == RedactionRule.passwordAssignment.mask, scalars.count > count else {
            return [secret]
        }
        return [secret, Redactor.Secret(text: String(scalars.prefix(count)), mask: secret.mask)]
    }

    private static func lines(of secret: Redactor.Secret) -> [Redactor.Secret] {
        secret.text.split(whereSeparator: \.isNewline)
            .filter {
                $0.count >= minimumCarriedLength
                    || ($0.count >= 4 && secret.mask == RedactionRule.passwordAssignment.mask)
            }
            .map { Redactor.Secret(text: native(String($0)), mask: secret.mask) }
    }

    public func forgetLastSaved() {
        answeredDiscards = discards()
        lastSecrets = nil
        pendingSecrets = nil
        resetMerge()
    }

    func resetMerge() {
        if heldBase != nil { store.savedPages.forgotHeld(at: clock()) }
        heldBase = nil
        lastSaved = nil
        changeDetector = ChangeDetector()
        provider.forgetLastRead()
        ocr?.reset()
    }

    public func momentCount() throws -> Int {
        try store.count()
    }

    private func redactedMoment(
        from snapshot: ScreenSnapshot,
        source: Moment.Source,
        redacted: String,
        carrying carried: [Redactor.Secret]
    ) -> Moment {
        let longestFirst = carried.sorted { $0.text.count > $1.text.count }
        let escaped = Self.native(carried.isEmpty ? redacted : redactor.redact(redacted))
        let text = Self.native(
            Self.masking(longestFirst, in: redactor.redactEscapes(redacted: escaped))
        )
        return Moment(
            timestamp: snapshot.capturedAt,
            appName: snapshot.appName,
            bundleID: snapshot.bundleID,
            windowTitle: redactor.redactURL(snapshot.windowTitle),
            url: snapshot.url.map(redactor.redactURL),
            text: text,
            source: source
        )
    }

    private static func native(_ text: String) -> String {
        guard !text.isContiguousUTF8 else { return text }
        var copy = text
        copy.makeContiguousUTF8()
        return (copy as NSString).isEqual(to: text) ? copy : text
    }

    private static func masking(_ secrets: [Redactor.Secret], in text: String) -> String {
        secrets.reduce(text) { masked, secret in
            masked.replacingOccurrences(of: secret.text, with: secret.mask)
        }
    }
}
