import AppKit
import ApplicationServices
import Foundation

enum Pointer {
    static func move(to point: CGPoint) {
        CGEvent(
            mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point,
            mouseButton: .left
        )?.post(tap: .cghidEventTap)
    }

    static func start(from path: String) -> Double? {
        (try? String(contentsOfFile: path, encoding: .utf8)).flatMap(Double.init)
    }

    static func value(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var found: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, name as CFString, &found) == .success
            ? found : nil
    }

    static func frame(_ node: AXUIElement) -> CGRect? {
        guard let place = value(node, kAXPositionAttribute),
            let extent = value(node, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(unsafeBitCast(place, to: AXValue.self), .cgPoint, &origin)
        AXValueGetValue(unsafeBitCast(extent, to: AXValue.self), .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    static func page(of processID: Int32) -> (area: CGRect, found: String)? {
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 2)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement],
            let window = windows.first(where: { (frame($0)?.width ?? 0) > 400 })
        else { return nil }
        var queue = [window]
        var looked = 0
        while !queue.isEmpty, looked < 1_500 {
            let node = queue.removeFirst()
            looked += 1
            if value(node, kAXRoleAttribute) as? String == "AXWebArea", let area = frame(node),
                area.width > 400
            {
                return (area, "read from the page")
            }
            queue += value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        guard let place = frame(window) else { return nil }
        let area = CGRect(
            x: place.minX, y: place.minY + 88, width: place.width, height: place.height - 88
        )
        return (area, "guessed from the window")
    }

    static func row(in area: CGRect) -> CGRect {
        CGRect(x: area.minX + 62, y: area.minY + 160, width: area.width - 124, height: 150)
    }

    static func drive(processID: Int32, go: String) async throws -> Bool {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            say("pointer NOT ALLOWED")
            return false
        }
        var start: Double?
        for _ in 0..<600 where start == nil {
            start = Self.start(from: go)
            if start == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let start, let page = page(of: processID) else {
            say("pointer NOTHING TO POINT AT")
            return false
        }
        let row = row(in: page.area)
        let park = CGPoint(x: page.area.midX, y: page.area.maxY - 20)
        say("pointer row \(row), \(page.found)")
        var last: CGPoint?
        while true {
            let now = Date().timeIntervalSince1970 - start
            if now >= Moves.length { break }
            let point =
                Moves.place(at: now).map { CGPoint(x: row.minX + $0 * row.width, y: row.midY) }
                ?? park
            if point != last { move(to: point) }
            last = point
            try await Task.sleep(for: .milliseconds(50))
        }
        move(to: park)
        return true
    }
}
