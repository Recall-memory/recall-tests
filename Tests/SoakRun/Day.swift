import Foundation

enum Phase: String {
    case busy, quiet, paused, meeting, locked, asleep
}

struct Day {
    let start: Date
    let scale: Double
    let hour: [(until: Double, phase: Phase)]

    init(start: Date, scale: Double, profile: String) {
        self.start = start
        self.scale = scale
        switch profile {
        case "call": hour = [(60, .meeting)]
        case "scripted":
            hour = [
                (9, .busy), (11, .paused), (18, .busy), (23, .quiet), (25, .paused), (40, .meeting), (44, .locked),
                (52, .busy), (57, .asleep), (60, .busy),
            ]
        case "idle": hour = [(3, .busy), (60, .quiet)]
        default:
            hour = [
                (18, .busy), (23, .quiet), (25, .paused), (40, .meeting), (44, .locked),
                (52, .busy), (57, .asleep), (60, .busy),
            ]
        }
    }

    func now(_ date: Date = Date()) -> (phase: Phase, since: TimeInterval, cycle: Int) {
        let minutes = date.timeIntervalSince(start) / 60 * scale
        let cycle = Int(minutes / 60)
        let minute = minutes - Double(cycle) * 60
        var from = 0.0
        for part in hour {
            if minute < part.until {
                let whole = hour.count == 1 ? minutes : minute - from
                return (part.phase, whole * 60 / scale, cycle)
            }
            from = part.until
        }
        return (.busy, 0, cycle)
    }

    static let tailLength = 2.5

    func tail(_ date: Date = Date()) -> Bool {
        let at = now(date)
        return [.locked, .asleep].contains(at.phase) && at.since < Self.tailLength
    }

    func untilStop(_ date: Date, within seconds: Double) -> Double? {
        guard ![.locked, .asleep].contains(now(date).phase) else { return nil }
        let later = now(date.addingTimeInterval(seconds))
        return [.locked, .asleep].contains(later.phase) && later.since < seconds ? seconds - later.since : nil
    }

    func recordsScreen(_ date: Date = Date()) -> Bool {
        [.busy, .meeting].contains(now(date).phase)
    }

    func talks(_ stream: String, _ date: Date = Date()) -> Bool {
        let at = now(date)
        let second = date.timeIntervalSince(start)
        switch at.phase {
        case .busy: return stream == "mic" && Int(second / 40) % 3 != 2
        case .meeting:
            let turn = Int(second / 25) % 5
            return stream == "mic" ? turn == 0 || turn == 3 : turn == 1 || turn == 2
        default: return false
        }
    }
}
