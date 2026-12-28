import AppKit
import CoreImage
import RecallCore
import RecallKit
import RecallStorage
import SwiftUI
import Testing

@testable import RecallApp
@testable import RecallScreen

private struct Colors {
    var red = 0
    var green = 0
    var pink = 0

    init(_ image: CGImage) {
        let (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        for start in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[start] > 190, bytes[start + 1] < 80, bytes[start + 2] < 80 { red += 1 }
            if bytes[start] < 110, bytes[start + 1] > 170, bytes[start + 2] < 130 { green += 1 }
            if bytes[start] > 180, bytes[start + 1] < 90, bytes[start + 2] > 180 { pink += 1 }
        }
    }
}

private func colors(_ buffer: CVPixelBuffer) throws -> Colors {
    let image = CIImage(cvPixelBuffer: buffer)
    return Colors(try #require(CIContext().createCGImage(image, from: image.extent)))
}

@MainActor
private final class Shown: ObservableObject {
    @Published var color = Color(red: 1, green: 0, blue: 0)
}

private struct OnePage: View {
    @ObservedObject var shown: Shown
    var body: some View { shown.color.frame(width: 240, height: 160) }
}

private final class Kept: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [ScreenFrame] = []
    var all: [ScreenFrame] { lock.withLock { frames } }
    func add(_ frame: ScreenFrame) { lock.withLock { frames.append(frame) } }
}

@MainActor
private func openPage(_ shown: Shown) -> (NSWindow, UInt32) {
    _ = NSApplication.shared
    let window = NSWindow(
        contentRect: NSRect(x: 80, y: 80, width: 240, height: 160),
        styleMask: .borderless,
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: OnePage(shown: shown))
    window.orderFrontRegardless()
    return (window, UInt32(window.windowNumber))
}

@MainActor
private func stall(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OwnWindowDrawingTests {
    private struct Counts {
        var shown = 0
        var covered = 0
        var shownAgain = 0
    }

    private func counts(_ kind: String, picture color: UInt32) async throws -> Counts {
        _ = NSApplication.shared
        let fixture = try TimelineFixture()
        defer { fixture.clean() }
        _ = try fixture.moment(18, updated: 30)
        _ = try await fixture.movie(20.5, first: color, second: color)
        _ = try fixture.moment(9_000, updated: 9_005, text: "Synthetic plain page")
        let panel = SearchPanelController()
        panel.present = { $0.orderFrontRegardless() }
        panel.frontmost = { nil }
        var state = MenuState()
        state.isDatabaseOpen = true
        panel.show(search: fixture.panel.search, state: state) { _ in true }
        defer { panel.dismiss() }
        let window = try #require(panel.window)
        let model = try #require(panel.model)
        func pink() throws -> Int {
            Colors(
                try #require(OwnWindowDrawing.image(of: window, showsCursor: false))
            ).pink
        }
        for _ in 0..<200 where model.pictures?.frames.isEmpty != false {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(model.pictures?.frames.count == 1)
        let split = fixture.start.addingTimeInterval(8_000)
        let pictured = try #require(model.items.firstIndex { $0.time < split })
        let plain = try #require(model.items.firstIndex { $0.time > split })
        switch kind {
        case "opened":
            model.selection = pictured
            model.open()
        case "timeline":
            model.openTimeline(at: pictured)
        default: break
        }
        try await Task.sleep(for: .milliseconds(1_800))
        #expect((model.detail != nil) == (kind == "opened"))
        #expect((model.timeline != nil) == (kind == "timeline"))
        var counts = Counts(shown: try pink())
        if kind == "list under a memory" {
            model.selection = plain
            model.open()
            try await Task.sleep(for: .milliseconds(1_200))
            #expect(model.detail != nil)
            counts.covered = try pink()
            model.back()
        } else {
            let settings = SettingsModel(
                dataDirectory: fixture.context.dataDirectory,
                usage: { nil },
                handle: { _ in }
            )
            settings.present(.general, state: state)
            model.showSettings(settings, starting: false)
            try await Task.sleep(for: .milliseconds(1_200))
            #expect(model.settings != nil)
            counts.covered = try pink()
            model.returnToSearch()
        }
        try await Task.sleep(for: .milliseconds(1_200))
        counts.shownAgain = try pink()
        return counts
    }

    @Test(arguments: ["list", "opened", "timeline", "list under a memory"])
    func aCoveredPageIsNotInThePictureOfThePageOverIt(_ kind: String) async throws {
        let gray = try await counts(kind, picture: 0xFF80_8080)
        let pink = try await counts(kind, picture: 0xFFFF_00FF)
        #expect(pink.shown > gray.shown + 200)
        #expect(pink.covered == gray.covered)
        #expect(pink.shownAgain > gray.shownAgain + 200)
    }

    @Test func aStalledAppNeverPutsThePageBeforeInThePicture() async throws {
        let shown = Shown()
        let (window, id) = openPage(shown)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let windows = OwnWindows()
        let kept = Kept()
        let camera = OwnWindowCamera(
            windows: windows,
            take: OwnWindowDrawing.drawn(showsCursor: false),
            deliver: { kept.add($0) }
        )
        windows.onChange { camera.look() }
        defer { camera.stop() }
        for turn in 1...3 {
            shown.color = Color(red: 1, green: 0, blue: 0)
            windows.show(id, as: UUID())
            try await Task.sleep(for: .milliseconds(300))
            #expect(kept.all.count == turn - 1)
            let allowed = UUID()
            shown.color = Color(red: 0.1, green: 0.9, blue: 0.2)
            windows.show(id, as: allowed)
            Task.detached {
                try? await Task.sleep(for: .milliseconds(20))
                windows.approve(allowed, isProven: true)
            }
            stall(0.6)
            for _ in 0..<200 where kept.all.count < turn {
                try await Task.sleep(for: .milliseconds(10))
            }
            let frame = try #require(kept.all.last)
            #expect(frame.ownWindow == allowed)
            let seen = try colors(frame.pixelBuffer)
            #expect(seen.red == 0 && seen.green > 1_000)
        }
    }

    @Test func aPageThatChangesWhileItIsDrawnIsNotKept() async throws {
        let shown = Shown()
        let (window, id) = openPage(shown)
        defer { window.close() }
        shown.color = Color(red: 0.1, green: 0.9, blue: 0.2)
        let windows = OwnWindows()
        let token = UUID()
        windows.show(id, as: token)
        windows.approve(token, isProven: true)
        let approved = try #require(windows.approved())
        let take = OwnWindowDrawing.drawn(showsCursor: false)
        #expect(await take(id, { windows.approved() == approved }) != nil)
        let picture = Task { await take(id, { windows.approved() == approved }) }
        windows.hold(token)
        shown.color = Color(red: 1, green: 0, blue: 0)
        #expect(await picture.value == nil)
    }

    @Test func aSheetAChildWindowOrAClosedWindowGivesNoPicture() async throws {
        let shown = Shown()
        let (window, id) = openPage(shown)
        let take = OwnWindowDrawing.drawn(showsCursor: false)
        #expect(await take(id, { true }) != nil)
        #expect(await take(id, { false }) == nil)
        let (child, _) = openPage(Shown())
        window.addChildWindow(child, ordered: .above)
        #expect(await take(id, { true }) == nil)
        window.removeChildWindow(child)
        #expect(await take(id, { true }) != nil)
        window.beginSheet(child) { _ in }
        #expect(window.attachedSheet != nil)
        #expect(await take(id, { true }) == nil)
        window.endSheet(child)
        child.close()
        window.close()
        #expect(await take(id, { true }) == nil)
    }
}
