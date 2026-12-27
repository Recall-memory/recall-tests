import Foundation

struct DropStretch: Equatable, Sendable {
    var from: ContinuousClock.Instant?
    var until: ContinuousClock.Instant?
    var reason: AudioDrop
}

struct HeldSystemAudio: Sendable {
    static let longestHold: Duration = .seconds(10)
    static let filterSettleTime: Duration = .seconds(2)
    private static let rate = Double(AudioChunk.transcriptionSampleRate)
    private static let mostSamples = Int(longestHold / .seconds(1) * rate)

    private var pieces: [AudioSamples] = []
    private var unconfirmed: [AudioSamples] = []
    private var heldSamples = 0
    private var keptFrom: ContinuousClock.Instant?
    private var soundMissed: TimeInterval = 0

    var missedSound: Bool { soundMissed >= ChunkingRules.standard.leastSpeech }

    mutating func miss(_ samples: ArraySlice<Float>) {
        guard samples.decibels >= ChunkingRules.standard.silenceGate ?? -50 else { return }
        soundMissed += Double(samples.count) / Self.rate
    }

    mutating func missEarlierSound() {
        soundMissed += ChunkingRules.standard.leastSpeech
    }

    init(keptFrom: ContinuousClock.Instant? = nil) {
        self.keptFrom = keptFrom
    }

    var oldest: ContinuousClock.Instant? {
        pieces.map(\.heardAt).min()
    }

    var heldSeconds: TimeInterval {
        unconfirmed.reduce(Double(heldSamples) / Self.rate) { $0 + $1.seconds }
    }

    mutating func hold(_ piece: AudioSamples) -> [AudioDrop: TimeInterval] {
        guard !piece.samples.isEmpty else { return [:] }
        guard let keptFrom, piece.heardAt >= keptFrom else {
            miss(piece.samples[...])
            return [.settling: piece.seconds]
        }
        pieces.append(piece)
        heldSamples += piece.samples.count
        var trimmed: TimeInterval = 0
        while heldSamples > Self.mostSamples, !pieces.isEmpty {
            let oldest = pieces.removeFirst()
            heldSamples -= oldest.samples.count
            miss(oldest.samples[...])
            trimmed += oldest.seconds
        }
        return trimmed > 0 ? [.holdFull: trimmed] : [:]
    }

    mutating func release(
        surveyedAt: ContinuousClock.Instant,
        suspectFrom: ContinuousClock.Instant? = nil,
        dropping silenced: [DropStretch] = [],
        unclearSince confirmed: ContinuousClock.Instant? = nil
    ) -> (released: [AudioSamples], dropped: [AudioDrop: TimeInterval]) {
        let cleared = min(surveyedAt, suspectFrom ?? surveyedAt)
        let count = pieces.prefix { $0.heardUntil <= cleared }.count
        var dropped: [AudioDrop: TimeInterval] = [:]
        var released: [AudioSamples] = []
        for piece in pieces.prefix(count) {
            if let reason = piece.firstOverlap(silenced) {
                miss(piece.samples[...])
                dropped[reason, default: 0] += piece.seconds
            } else {
                released.append(piece)
            }
        }
        pieces.removeFirst(count)
        let suspect = pieces.prefix { $0.heardUntil <= surveyedAt }
        for piece in Array(suspect) { miss(piece.samples[...]) }
        let suspectSeconds = suspect.reduce(0) { $0 + $1.seconds }
        if suspectSeconds > 0 { dropped[.windowEvent, default: 0] += suspectSeconds }
        pieces.removeFirst(suspect.count)
        heldSamples = pieces.reduce(0) { $0 + $1.samples.count }
        released = unconfirmed + released
        unconfirmed = []
        if let confirmed {
            let known = released.prefix { $0.heardUntil <= confirmed }.count
            unconfirmed = Array(released.dropFirst(known))
            released.removeSubrange(known...)
        }
        return (released, dropped)
    }

    mutating func drop(heardBefore instant: ContinuousClock.Instant) -> TimeInterval {
        let early = pieces.filter { $0.heardAt < instant }
        for piece in early { miss(piece.samples[...]) }
        let gone = early.reduce(0) { $0 + $1.seconds }
        pieces.removeAll { $0.heardAt < instant }
        heldSamples = pieces.reduce(0) { $0 + $1.samples.count }
        keptFrom = keptFrom.map { max($0, instant) }
        return gone
    }

    mutating func drop(overlapping silenced: [DropStretch]) -> [AudioDrop: TimeInterval] {
        var dropped: [AudioDrop: TimeInterval] = [:]
        var gone: [AudioSamples] = []
        pieces.removeAll { piece in
            guard let reason = piece.firstOverlap(silenced) else { return false }
            dropped[reason, default: 0] += piece.seconds
            gone.append(piece)
            return true
        }
        for piece in gone { miss(piece.samples[...]) }
        heldSamples = pieces.reduce(0) { $0 + $1.samples.count }
        return dropped
    }

    mutating func dropUncleared() -> TimeInterval {
        for piece in pieces { miss(piece.samples[...]) }
        defer {
            pieces = []
            heldSamples = 0
        }
        return pieces.reduce(0) { $0 + $1.seconds }
    }

    mutating func dropAll() -> TimeInterval {
        defer {
            pieces = []
            unconfirmed = []
            heldSamples = 0
        }
        for piece in unconfirmed + pieces { miss(piece.samples[...]) }
        return heldSeconds
    }
}

extension AudioSamples {
    var seconds: TimeInterval {
        Double(samples.count) / Double(AudioChunk.transcriptionSampleRate)
    }

    var length: Duration {
        .nanoseconds(
            Int64(samples.count) * 1_000_000_000 / Int64(AudioChunk.transcriptionSampleRate)
        )
    }

    var heardUntil: ContinuousClock.Instant {
        heardAt + length
    }

    func overlaps(_ stretch: DropStretch) -> Bool {
        (stretch.from.map { $0 < heardUntil } ?? true)
            && (stretch.until.map { heardAt <= $0 } ?? true)
    }

    func firstOverlap(_ stretches: [DropStretch]) -> AudioDrop? {
        stretches.first { overlaps($0) }?.reason
    }
}
