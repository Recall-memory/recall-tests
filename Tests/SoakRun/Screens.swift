import Foundation
import RecallScreen

struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

enum Scene: String, CaseIterable {
    case document, scroll, chat, code, terminal
}

struct ScreenMaker {
    var random: Seeded
    let scene: Scene
    let serial: Int
    var lines: [String]
    var top = 0
    var step = 0

    static let words = [
        "the", "and", "of", "review", "budget", "meeting", "notes", "quarter", "plan", "draft",
        "update", "status", "ticket", "invoice", "design", "chart", "report", "launch", "week",
        "karlo", "mirent", "travel", "dosun", "pelor", "inba", "quater", "lymon", "rigazo", "fenul",
        "cheda", "ranis", "oupra", "velmi", "sorten", "badrik", "zolen", "marit", "hespa", "tukel",
    ]

    init(_ scene: Scene, serial: Int = 0) {
        self.scene = scene
        self.serial = serial
        random = Seeded(state: UInt64(serial * 101 + 7) &+ UInt64(scene.rawValue.count * 13))
        lines = []
        let count: Int
        switch scene {
        case .document: count = 110
        case .scroll: count = 600
        case .chat: count = 70
        case .code: count = 900
        case .terminal: count = 160
        }
        for _ in 0..<count { lines.append(makeLine()) }
    }

    mutating func word() -> String {
        let base = Self.words[Int(random.next() % UInt64(Self.words.count))]
        return random.next() % 5 == 0 ? base + String(random.next() % 900) : base
    }

    mutating func sentence(_ count: Int) -> String {
        (0..<count).map { _ in word() }.joined(separator: " ")
    }

    mutating func makeLine() -> String {
        switch scene {
        case .document: return sentence(12 + Int(random.next() % 10))
        case .scroll: return sentence(8 + Int(random.next() % 10))
        case .chat: return sentence(4 + Int(random.next() % 14))
        case .code:
            switch random.next() % 6 {
            case 0: return "+    let \(word()) = \(word())(\(word()): \(random.next() % 100))"
            case 1: return "-    return \(word()).\(word()) + \(word()).count"
            case 2: return "     \(word()): \(word()), // \(sentence(4))"
            case 3: return "     if key == \(word()) { token = \(word()) }"
            case 4: return "     GET /\(word())/\(word())?page=\(random.next() % 90)&q=\(word())%20\(word())"
            default: return "     func \(word())(_ \(word()): String) -> Int {"
            }
        case .terminal:
            return "[\(random.next() % 9_999)] \(word())/\(word()).swift:\(random.next() % 900): \(sentence(6))"
        }
    }

    mutating func next(at date: Date) -> ScreenSnapshot {
        step += 1
        var app = "Editor"
        var title = "Plan \(serial)"
        var url: String?
        var text: [String]
        switch scene {
        case .document:
            let row = Int(random.next() % UInt64(lines.count))
            if random.next() % 100 < 60 { lines[row] += " " + word() }
            if random.next() % 100 < 4 { lines.append(makeLine()) }
            text = ["File Edit View Window Help", title] + lines + ["\(step * 3) words"]
        case .scroll:
            app = "Reader"
            title = "Article \(serial) - Wiki"
            url = "https://wiki.example.test/article/\(serial)"
            if random.next() % 100 < 60 { top = (top + 2 + Int(random.next() % 9)) % (lines.count - 60) }
            text = ["Back Forward Reload", title] + lines[top..<(top + 60)]
        case .chat:
            app = "Messages"
            title = "Chat \(serial)"
            if random.next() % 100 < 12 {
                lines.removeFirst()
                lines.append(makeLine())
            }
            text = ["Search", "\(9 + step / 1_800):\(String(format: "%02d", step / 30 % 60))"] + lines
        case .code:
            app = "Code"
            title = "File\(serial).swift"
            if random.next() % 100 < 70 {
                let row = top + Int(random.next() % 70)
                lines[row] += String(word().prefix(3))
            }
            if random.next() % 100 < 15 { top = (top + 5 + Int(random.next() % 20)) % (lines.count - 220) }
            text = ["EXPLORER", title] + lines[top..<(top + 220)]
        case .terminal:
            app = "Terminal"
            title = "make \(serial)"
            for _ in 0..<(1 + Int(random.next() % 5)) {
                lines.removeFirst()
                lines.append(makeLine())
            }
            text = lines
        }
        return ScreenSnapshot(
            appName: app,
            bundleID: "test.example.\(app.lowercased())",
            windowTitle: title,
            url: url,
            text: text.joined(separator: "\n"),
            capturedAt: date
        )
    }
}
