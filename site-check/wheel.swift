import AppKit
CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 500, y: 400), mouseButton: .left)?.post(tap: .cghidEventTap)
usleep(300_000)
for _ in 0..<500 {
    CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -7, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
    usleep(36_000)
}
