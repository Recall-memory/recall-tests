import RecallCore

struct FilterSync: Sendable {
    static let retryDelays: [Duration] = [
        .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15),
    ]
    static let failureNote = "the screen filter could not be updated, retrying"

    enum Outcome: Equatable, Sendable {
        case unchanged
        case adopted
        case applied(tightened: Bool)
        case failed(retryIn: Duration, tightened: Bool)
        case waiting(tightened: Bool)
    }

    private struct Unconfirmed: Sendable {
        var processes: Set<Int32>
        var excluded: Set<UInt32>
        var restricted: Set<UInt32>
        var waitingForPrivacy: Bool
        var ownWindows: Set<UInt32>

        init(_ plan: CaptureFilterPlan, tightening: Bool, previous: Unconfirmed?) {
            processes = plan.streamProcessIDs
            excluded = plan.exceptedWindowIDs
            restricted = excluded.union(plan.localOnlyBrowserWindows.keys)
            waitingForPrivacy = tightening
            ownWindows = Set(plan.ownWindows.keys)
            if let previous {
                processes.formUnion(previous.processes)
                excluded.formIntersection(previous.excluded)
                restricted.formIntersection(previous.restricted)
                ownWindows.formUnion(previous.ownWindows)
                waitingForPrivacy = waitingForPrivacy || previous.waitingForPrivacy
            }
        }

        func requiresHold(for plan: CaptureFilterPlan) -> Bool {
            waitingForPrivacy || !plan.leftOutProcessIDs.isDisjoint(with: processes)
                || !plan.exceptedWindowIDs.isSubset(of: excluded)
                || !restricted.isSuperset(of: plan.localOnlyBrowserWindows.keys)
                || !ownWindows.isSubset(of: plan.ownWindows.keys)
        }
    }

    private(set) var onDisplay: [UInt32: CaptureFilterPlan] = [:]
    private var unconfirmed: [UInt32: Unconfirmed] = [:]
    private var applied: [UInt32: Set<Int32>] = [:]
    private(set) var failures = 0
    private(set) var retryAt: ContinuousClock.Instant?
    private(set) var agreed: CaptureFilterPlan?

    var note: String? { failures > 0 ? Self.failureNote : nil }

    var isFailing: Bool { failures > 0 }

    mutating func started(on displays: [UInt32], plan: CaptureFilterPlan) {
        onDisplay = Dictionary(uniqueKeysWithValues: displays.map { ($0, plan) })
        unconfirmed = [:]
        applied = onDisplay.mapValues(\.streamProcessIDs)
        agreed = plan
        failures = 0
        retryAt = nil
    }

    mutating func reset() {
        self = FilterSync()
    }

    func behind(_ target: CaptureFilterPlan, displays: [UInt32]) -> [UInt32] {
        displays.filter { change(to: target, on: $0) != CaptureFilterPlan.StreamChange.none }
    }

    func onlyShowsMore(_ target: CaptureFilterPlan, displays: [UInt32]) -> Bool {
        target.savesEveryWindow && !isFailing && agreed != nil
            && displays.allSatisfy { change(to: target, on: $0) != .tightens }
    }

    private func change(to target: CaptureFilterPlan, on display: UInt32)
        -> CaptureFilterPlan.StreamChange
    {
        guard let shown = onDisplay[display] else { return .tightens }
        if target.savesEveryWindow, let real = applied[display],
            !target.leftOutProcessIDs.isDisjoint(with: real)
        {
            return .tightens
        }
        let change = target.streamChange(from: shown)
        guard let pending = unconfirmed[display] else { return change }
        if pending.requiresHold(for: target) { return .tightens }
        return change == .none ? .refreshesEvidence : change
    }

    mutating func sync(
        to target: CaptureFilterPlan,
        displays: [UInt32],
        now: ContinuousClock.Instant,
        gate: CaptureGate,
        exclusions: ExclusionList,
        apply: @Sendable (UInt32) async -> Bool
    ) async -> Outcome {
        let generation = gate.generation
        let relabels = agreed.map { target.makesLocalOnly(beyond: $0) } ?? false
        let behind = behind(target, displays: displays)
        guard !behind.isEmpty else {
            for display in displays { onDisplay[display] = target }
            guard isFailing || agreed != target else { return .unchanged }
            let recovered = isFailing
            succeed(target, gate: gate, exclusions: exclusions)
            return recovered || relabels ? .applied(tightened: relabels) : .adopted
        }
        let tightening =
            relabels || behind.contains { change(to: target, on: $0) == .tightens }
        if tightening {
            gate.filterChanging()
        }
        if let retryAt, now < retryAt {
            return .waiting(tightened: tightening)
        }
        if !tightening {
            gate.filterApplied(target, exclusions: exclusions)
            agreed = target
        }
        for display in behind {
            if await apply(display) {
                onDisplay[display] = target
                unconfirmed[display] = nil
                applied[display] = target.streamProcessIDs
            } else if target.recordingEvidence {
                unconfirmed[display] = Unconfirmed(
                    target,
                    tightening: tightening,
                    previous: unconfirmed[display]
                )
            }
        }
        guard self.behind(target, displays: displays).isEmpty else {
            let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
            failures += 1
            retryAt = now + delay
            if tightening { agreed = nil }
            return .failed(retryIn: delay, tightened: tightening)
        }
        succeed(target, gate: gate, exclusions: exclusions, generation: generation)
        return .applied(tightened: tightening)
    }

    private mutating func succeed(
        _ target: CaptureFilterPlan,
        gate: CaptureGate,
        exclusions: ExclusionList,
        generation: Int? = nil
    ) {
        gate.filterApplied(target, exclusions: exclusions, generation: generation)
        agreed = target
        failures = 0
        retryAt = nil
    }
}
