nonisolated enum MeetingPreference: String, CaseIterable, Sendable {
    case off, ask, always
}

nonisolated struct MeetingConsent: Sendable {
    private(set) var prompt: MeetingEndpoint?
    private(set) var active: MeetingEndpoint?
    private(set) var waiting: MeetingEndpoint?

    private var preference: MeetingPreference = .off
    private(set) var confirmed = false
    private var refused: [MeetingEndpoint] = []
    private var lapsed: [MeetingEndpoint] = []
    private var unanswered: [MeetingEndpoint] = []
    private var soundGaveUp = false
    private static let repeats = 3

    init() {}

    var current: MeetingEndpoint? {
        prompt ?? waiting ?? active
    }

    mutating func observe(_ signal: MeetingSignal, preferences: [MeetingApp: MeetingPreference]) {
        switch signal {
        case .none:
            self = MeetingConsent()
        case .uncertain:
            lapse()
        case .possible(let endpoint), .confirmed(let endpoint):
            if let current, current != endpoint {
                stop()
            }
            let isConfirmed = signal == .confirmed(endpoint)
            guard !refused.contains(endpoint), isConfirmed || !lapsed.contains(endpoint)
            else { return }

            let next = preferences[endpoint.app] ?? .off
            guard next != .off,
                !endpoint.app.asksEveryTime || next == .ask,
                preference != .always || next == .always
            else {
                stop()
                return
            }
            guard !confirmed || isConfirmed else {
                lapse()
                return
            }

            lapsed.removeAll { $0 == endpoint }
            confirmed = isConfirmed
            if next != preference {
                preference = next
                prompt = next == .ask ? endpoint : nil
                waiting = next == .always ? endpoint : nil
            }
            if confirmed, waiting == endpoint {
                waiting = nil
                active = endpoint
            }
        }
    }

    mutating func accept(_ endpoint: MeetingEndpoint) {
        guard prompt == endpoint else { return }
        prompt = nil
        unanswered.removeAll { $0 == endpoint }
        if confirmed || endpoint.app.asksEveryTime {
            active = endpoint
        } else {
            waiting = endpoint
        }
    }

    mutating func decline(_ endpoint: MeetingEndpoint) {
        guard prompt == endpoint else { return }
        stop()
    }

    mutating func continueUnconfirmed() {
        confirmed = false
    }

    mutating func giveUpSound() {
        soundGaveUp = true
    }

    var givenUp: [MeetingEndpoint] { refused.filter { $0.app == .other } }
    var askedAgain: MeetingEndpoint? { lapsed.last { $0.app == .other } }

    func isSuppressed(_ endpoint: MeetingEndpoint) -> Bool {
        refused.contains(endpoint) || lapsed.contains(endpoint)
    }

    mutating func interrupt() {
        stop()
        refused += lapsed
        lapsed = []
    }

    mutating func refuseOffers(for endpoint: MeetingEndpoint) {
        decline(endpoint)
        guard lapsed.contains(endpoint) else { return }
        lapsed.removeAll { $0 == endpoint }
        refused.append(endpoint)
    }

    mutating func lapse() {
        guard let current else { return }
        let isOver = preference == .always && active != nil
        let wasRepeated = unanswered.filter { $0 == current }.count >= Self.repeats
        guard !isOver, !soundGaveUp, !wasRepeated else {
            stop()
            return
        }
        lapsed.append(current)
        unanswered.append(current)
        clear()
    }

    mutating func stop() {
        guard let current else { return }
        refused.append(current)
        clear()
    }

    private mutating func clear() {
        prompt = nil
        active = nil
        waiting = nil
        confirmed = false
        preference = .off
        soundGaveUp = false
    }
}
