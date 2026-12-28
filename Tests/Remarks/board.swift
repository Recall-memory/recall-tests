import AppKit
import ImageIO

setbuf(stdout, nil)
let words = CommandLine.arguments

struct PageWords {
    var id: Int
    var title: String
    var lines: [String]
    var buttons: [String]
    var isMoving: Bool

    init?(_ id: Int, in file: String) {
        guard let data = FileManager.default.contents(atPath: file),
            let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let pages = all["pages"] as? [[String: Any]],
            let page = pages.first(where: { $0["id"] as? Int == id })
        else { return nil }
        self.id = id
        title = page["title"] as? String ?? "Page \(id)"
        lines = page["lines"] as? [String] ?? []
        buttons = page["buttons"] as? [String] ?? []
        isMoving = page["moving"] as? Bool ?? false
    }
}

final class Marks: NSView {
    static let cell: CGFloat = 36
    let id: Int

    init(_ id: Int) {
        self.id = id
        super.init(frame: NSRect(x: 0, y: 0, width: Self.cell * 10, height: Self.cell))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        for place in 0..<10 {
            let color =
                place == 0 || place == 9
                ? NSColor(srgbRed: 0.95, green: 0, blue: 0.95, alpha: 1)
                : id >> (8 - place) & 1 == 1
                    ? NSColor(srgbRed: 0, green: 0.9, blue: 0.95, alpha: 1)
                    : NSColor(srgbRed: 0.98, green: 0.9, blue: 0, alpha: 1)
            color.setFill()
            NSRect(x: CGFloat(place) * Self.cell, y: 0, width: Self.cell, height: Self.cell).fill()
        }
    }
}

final class Mover: NSView {
    var step = 0

    override func draw(_ dirty: NSRect) {
        NSColor(white: 0.85, alpha: 1).setFill()
        bounds.fill()
        NSColor(srgbRed: 0.2, green: 0.35, blue: 0.6, alpha: 1).setFill()
        let x = CGFloat(step * 13 % 1_000) / 1_000 * bounds.width
        NSRect(x: x, y: 0, width: bounds.width * 0.15, height: bounds.height).fill()
        NSColor(srgbRed: 0.5, green: 0.4, blue: 0.2, alpha: 1).setFill()
        let y = CGFloat(step * 7 % 100) / 100 * bounds.height
        NSRect(x: 0, y: y, width: bounds.width, height: 24).fill()
    }
}

final class Board: NSObject, NSApplicationDelegate {
    let page: PageWords
    let display: UInt32
    var window: NSWindow?
    var buttons: [String: NSButton] = [:]
    var small: NSWindow?
    var extra: NSWindow?

    init(page: PageWords, display: UInt32) {
        self.page = page
        self.display = display
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard
            let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[key] as? NSNumber)?.uint32Value == display
            })
        else {
            print("NO DISPLAY")
            exit(1)
        }
        let area = screen.visibleFrame
        let frame = area.insetBy(dx: area.width * 0.12, dy: area.height * 0.1)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = page.title
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        window.appearance = NSAppearance(named: .aqua)
        fill(window)
        window.setFrame(frame, display: true)
        self.window = window
        print("READY")
        Thread.detachNewThread { [weak self] in
            while let line = readLine() {
                DispatchQueue.main.async { self?.obey(line) }
            }
            exit(0)
        }
    }

    func fill(_ window: NSWindow) {
        let marks = Marks(page.id)
        marks.widthAnchor.constraint(equalToConstant: Marks.cell * 10).isActive = true
        marks.heightAnchor.constraint(equalToConstant: Marks.cell).isActive = true
        let title = NSTextField(labelWithString: page.title)
        title.font = .boldSystemFont(ofSize: 30)
        var parts: [NSView] = [marks, title]
        for line in page.lines {
            let label = NSTextField(labelWithString: line)
            label.font = .systemFont(ofSize: 20)
            parts.append(label)
        }
        for name in page.buttons {
            let button = NSButton(title: name, target: nil, action: nil)
            button.font = .systemFont(ofSize: 20)
            button.controlSize = .large
            button.toolTip = "About \(name)"
            buttons[name] = button
            parts.append(button)
        }
        if page.isMoving {
            let mover = Mover()
            mover.widthAnchor.constraint(equalToConstant: 640).isActive = true
            mover.heightAnchor.constraint(equalToConstant: 260).isActive = true
            parts.append(mover)
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                mover.step += 1
                mover.needsDisplay = true
            }
        }
        for part in parts.dropFirst() where !(part is Mover) {
            (part as? NSTextField)?.textColor = .black
        }
        let stack = NSStackView(views: parts)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
        ])
    }

    func plain(_ title: String, size: NSSize, style: NSWindow.StyleMask) -> NSWindow {
        let below = window?.frame ?? .zero
        let made = NSWindow(
            contentRect: NSRect(
                x: below.midX,
                y: below.midY - size.height,
                width: size.width,
                height: size.height
            ),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        made.title = title
        made.isReleasedWhenClosed = false
        made.backgroundColor = NSColor(white: 0.93, alpha: 1)
        made.appearance = NSAppearance(named: .aqua)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 20)
        label.textColor = .black
        label.frame = NSRect(x: 20, y: size.height / 2 - 14, width: size.width - 40, height: 28)
        made.contentView?.addSubview(label)
        made.orderFrontRegardless()
        return made
    }

    func obey(_ line: String) {
        guard let window else { return }
        if line == "show" {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            print("SHOWN", Date().timeIntervalSince1970)
        } else if line == "front" {
            print("FRONT", NSApp.isActive && window.isKeyWindow ? 1 : 0)
        } else if line == "corner" {
            let height = NSScreen.screens[0].frame.maxY
            print("AT", window.frame.midX, height - window.frame.maxY + 14)
        } else if line == "hide" {
            window.orderOut(nil)
            print("HIDDEN", Date().timeIntervalSince1970)
        } else if line.hasPrefix("where "), let button = buttons[String(line.dropFirst(6))] {
            let inWindow = button.convert(button.bounds, to: nil)
            let place = window.convertToScreen(inWindow)
            let height = NSScreen.screens[0].frame.maxY
            print("AT", place.midX, height - place.midY)
        } else if line.hasPrefix("box "), let button = buttons[String(line.dropFirst(4))],
            let screen = window.screen
        {
            let place = window.convertToScreen(button.convert(button.bounds, to: nil))
            print(
                "BOX",
                place.minX - screen.frame.minX,
                screen.frame.maxY - place.maxY,
                place.width,
                place.height,
                screen.frame.minX,
                NSScreen.screens[0].frame.maxY - screen.frame.maxY,
                screen.frame.width
            )
        } else if line.hasPrefix("small ") {
            let earlier = small
            small = plain(
                String(line.dropFirst(6)),
                size: NSSize(width: 260, height: 120),
                style: []
            )
            earlier?.orderOut(nil)
            print("SMALL", Date().timeIntervalSince1970)
        } else if line == "no small" {
            small?.orderOut(nil)
            small = nil
            print("NO SMALL", Date().timeIntervalSince1970)
        } else if line.hasPrefix("open ") {
            extra = plain(
                String(line.dropFirst(5)),
                size: NSSize(width: 420, height: 260),
                style: [.titled]
            )
            print("OPENED", Date().timeIntervalSince1970)
        } else {
            print("UNKNOWN")
        }
    }
}

enum Mouse {
    static let source = CGEventSource(stateID: .hidSystemState)

    static func send(_ type: CGEventType, _ point: CGPoint) {
        CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        )?.post(tap: .cghidEventTap)
    }

    static func obey(_ line: String) {
        let parts = line.split(separator: " ")
        if parts.count == 3, let x = Double(parts[1]), let y = Double(parts[2]) {
            let point = CGPoint(x: x, y: y)
            send(.mouseMoved, point)
            if parts[0] == "click" {
                usleep(50_000)
                send(.leftMouseDown, point)
                usleep(50_000)
                send(.leftMouseUp, point)
            } else if parts[0] == "scroll" {
                for distance in [-300, 300] as [Int32] {
                    usleep(300_000)
                    CGEvent(
                        scrollWheelEvent2Source: source,
                        units: .pixel,
                        wheelCount: 1,
                        wheel1: distance,
                        wheel2: 0,
                        wheel3: 0
                    )?.post(tap: .cghidEventTap)
                }
            }
        } else if line == "escape" {
            for isDown in [true, false] {
                CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: isDown)?
                    .post(tap: .cghidEventTap)
            }
        }
        print("DONE")
    }
}

enum Look {
    static func pages(in path: String) -> [Int]? {
        guard
            let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        func kind(_ x: Int, _ y: Int) -> Character {
            let at = (y * width + x) * 4
            let (r, g, b) = (bytes[at] > 140, bytes[at + 1] > 140, bytes[at + 2] > 140)
            switch (r, g, b) {
            case (true, false, true): return "m"
            case (false, true, true): return "c"
            case (true, true, false): return "y"
            default: return "-"
            }
        }
        var found: [Int: Int] = [:]
        for y in stride(from: 0, to: height, by: 3) {
            var x = 0
            while x < width {
                guard kind(x, y) == "m" else {
                    x += 1
                    continue
                }
                let start = x
                while x < width, kind(x, y) == "m" { x += 1 }
                let cell = x - start
                guard cell >= 6,
                    let last =
                        (start + 8 * cell..<max(start + 8 * cell, min(width, start + 11 * cell)))
                        .first(where: { kind($0, y) == "m" })
                else { continue }
                var end = last
                while end < width, kind(end, y) == "m" { end += 1 }
                let unit = Double(end - start) / 10
                var number = 0
                var isWhole = true
                for place in 1...8 {
                    let shown = kind(start + Int(unit * (Double(place) + 0.5)), y)
                    isWhole = isWhole && (shown == "c" || shown == "y")
                    number = number * 2 + (shown == "c" ? 1 : 0)
                }
                if isWhole { found[number, default: 0] += 1 }
            }
        }
        return found.filter { $0.value >= 3 }.keys.sorted()
    }
}

if words.count == 3, words[1] == "look" {
    guard let pages = Look.pages(in: words[2]) else {
        print("UNREADABLE")
        exit(1)
    }
    print((["PAGES"] + pages.map(String.init)).joined(separator: " "))
} else if words.count == 2, words[1] == "mouse" {
    while let line = readLine() { Mouse.obey(line) }
} else if words.count == 5, words[1] == "board", let id = Int(words[3]),
    let display = UInt32(words[4]), let page = PageWords(id, in: words[2])
{
    let app = NSApplication.shared
    let board = Board(page: page, display: display)
    app.delegate = board
    app.setActivationPolicy(.regular)
    withExtendedLifetime(board) { app.run() }
} else {
    exit(2)
}
