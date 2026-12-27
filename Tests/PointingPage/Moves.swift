import Foundation

enum PageKind: String, CaseIterable, Sendable {
    case plain, tooltip, link, title, apps, vault

    var opensSmallWindows: Bool { self == .tooltip || self == .link }
}

enum Way: String, Sendable {
    case steady, plain, every

    var isSteady: Bool { self != .plain }
}

struct Phase: Sendable {
    var name: String
    var from: Double
    var to: Double
}

enum Moves {
    static let lead = 6.0
    static let tail = 12.0
    static let days = 365
    static let sweep = 4.0
    static let cycle = 3.0
    static let travel = 0.5
    static let tooltipAfter = 0.6
    static let phases = [
        Phase(name: "still before", from: 0, to: 20),
        Phase(name: "moving", from: 20, to: 60),
        Phase(name: "with rests", from: 60, to: 100),
        Phase(name: "still after", from: 100, to: 120),
    ]
    static let length = 120.0
    static let whole = Phase(name: "whole", from: 0, to: length)

    static func isOnRow(at time: Double) -> Bool { time >= 20 && time < 100 }

    static func place(at time: Double) -> Double? {
        guard isOnRow(at: time) else { return nil }
        if time < 60 {
            let turn = ((time - 20) / sweep).truncatingRemainder(dividingBy: 2)
            return turn <= 1 ? turn : 2 - turn
        }
        let count = Int((time - 60) / cycle)
        let into = (time - 60) - Double(count) * cycle
        let share = min(1, into / travel)
        return rest(count - 1) + (rest(count) - rest(count - 1)) * share
    }

    static func rest(_ index: Int) -> Double {
        index < 0 ? 0 : Double((index * 37 + 23) % 97) / 96
    }

    static func tooltip(at time: Double) -> Int? {
        guard time >= 60, time < 100 else { return nil }
        let count = Int((time - 60) / cycle)
        let into = (time - 60) - Double(count) * cycle
        return into >= travel + tooltipAfter ? count : nil
    }

    static func day(at place: Double) -> Int {
        min(days - 1, max(0, Int(place * Double(days))))
    }

    static func name(ofDay day: Int) -> String {
        let months = [
            ("January", 31), ("February", 28), ("March", 31), ("April", 30), ("May", 31),
            ("June", 30), ("July", 31), ("August", 31), ("September", 30), ("October", 31),
            ("November", 30), ("December", 31),
        ]
        var left = day
        for (month, length) in months {
            if left < length { return "\(month) \(left + 1)" }
            left -= length
        }
        return "December 31"
    }

    static func check() -> Bool {
        var good = Moves.name(ofDay: 0) == "January 1" && Moves.name(ofDay: 364) == "December 31"
        var places = Set<Int>()
        var tooltips = Set<Int>()
        for step in 0..<Int(length * 20) {
            let time = Double(step) / 20
            guard let place = place(at: time) else {
                if tooltip(at: time) != nil { good = false }
                continue
            }
            if place < 0 || place > 1 { good = false }
            places.insert(day(at: place))
            if let tooltip = tooltip(at: time) { tooltips.insert(tooltip) }
        }
        say("pointcheck moves: \(places.count) days touched, \(tooltips.count) rests")
        return good && places.count > 60 && (12...14).contains(tooltips.count)
    }
}
