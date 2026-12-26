import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import SwiftUI
import Testing

@testable import RecallApp

private let pictures = ProcessInfo.processInfo.environment["RECALL_LOST_SETTINGS_PICTURE"]

private let looks: [(name: String, appearance: NSAppearance.Name)] = [
    ("light", .aqua), ("dark", .darkAqua),
]

@MainActor
private func canvas(_ size: NSSize, _ draw: () -> Void) throws -> NSBitmapImageRep {
    let bitmap = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
    )
    bitmap.size = size
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    draw()
    return bitmap
}

@MainActor
private func save(_ view: NSView, _ name: String, in folder: URL) throws {
    view.layoutSubtreeIfNeeded()
    let area = NSRect(origin: .zero, size: view.bounds.size)
    let drawn = try canvas(area.size) {}
    view.cacheDisplay(in: view.bounds, to: drawn)
    let whole = try canvas(area.size) {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
        }
        area.fill()
        drawn.draw(
            in: area,
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: false,
            hints: nil
        )
    }
    let png = try #require(whole.representation(using: .png, properties: [:]))
    try png.write(to: folder.appendingPathComponent("\(name).png"))
}

@MainActor
@Test(.enabled(if: pictures != nil), .timeLimit(.minutes(2)))
func theLostSettingsTextsDrawInMemory() async throws {
    _ = NSApplication.shared
    let folder = URL(fileURLWithPath: try #require(pictures))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var sizes: [String] = []
    var windows: [NSWindow] = []

    func scrolling(_ view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrolling($0) }
    }

    let messages: [(name: String, title: String, text: String, buttons: [String])] = [
        (
            "1-opened-without-the-file", LostSettings.title, LostSettings.message,
            ["Show Folder", "Not Now", "Start Without It…"]
        ),
        (
            "2-start-without-it", LostSettings.confirmTitle, LostSettings.confirmMessage,
            ["Cancel", "Start Without It"]
        ),
    ]
    for message in messages {
        for look in looks {
            let alert = NSAlert()
            alert.alertStyle = message.title == LostSettings.title ? .critical : .warning
            alert.messageText = message.title
            alert.informativeText = message.text
            for name in message.buttons {
                let button = alert.addButton(withTitle: name)
                if name == "Not Now" { button.keyEquivalent = "\u{1b}" }
                if name == "Start Without It" { button.markDestructive() }
            }
            let window = alert.window
            windows.append(window)
            window.appearance = NSAppearance(named: look.appearance)
            alert.layout()
            let content = try #require(window.contentView)
            try save(content.superview ?? content, "\(message.name)-\(look.name)", in: folder)
            let hidden = scrolling(content).map {
                Int(($0.documentView?.frame.height ?? 0) - $0.contentSize.height)
            }
            sizes.append(
                "\(message.name)-\(look.name): \(Int(window.frame.width)) x "
                    + "\(Int(window.frame.height)) points, text to scroll \(hidden)"
            )
            #expect(window.frame.height < 700)
            #expect(hidden.allSatisfy { $0 <= 0 })
            #expect(!window.isVisible)
        }
    }

    let data = folder.appendingPathComponent("made-up-data")
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: ConfigFile.url(in: data))
    try SettingsFileMark.keep(in: data)
    try FileManager.default.removeItem(at: ConfigFile.url(in: data))
    let pages: [(name: String, section: SettingsSection, isRunning: Bool)] = [
        ("3-never-recorded", .neverRecorded, true),
        ("4-hidden-from-ai", .hiddenApps, true),
        ("5-never-recorded-stopped", .neverRecorded, false),
    ]
    for page in pages {
        var state = MenuState()
        state.isDatabaseOpen = page.isRunning
        state.settingsWentMissing = page.isRunning
        if page.isRunning {
            state.lastTick = .recording
        } else {
            state.openFailure = ConfigFileError.lost
        }
        let model = SettingsModel(
            login: LoginItem(service: FakeLoginItemService(afterRegister: .enabled)),
            dataDirectory: data,
            usage: { nil },
            handle: { _ in }
        )
        if page.isRunning { model.exclusionsInUse = { .defaults } }
        model.present(page.section, state: state)
        model.refresh()
        if page.section == .neverRecorded {
            #expect(model.neverRecorded == nil)
        } else {
            #expect(model.hiddenAppsUnavailable)
        }
        #expect(
            NeverRecordedSection.unreadable(model)
                == (page.isRunning ? NeverRecordedSection.missing : LostSettings.message)
        )
        for size in [NSSize(width: 720, height: 490), NSSize(width: 620, height: 360)] {
            for look in looks {
                let host = NSHostingView(
                    rootView: SettingsView(model: model)
                        .frame(width: size.width, height: size.height)
                        .background(Color(nsColor: .windowBackgroundColor))
                )
                host.appearance = NSAppearance(named: look.appearance)
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(300))
                #expect(host.window == nil)
                try save(host, "\(page.name)-\(Int(size.width))-\(look.name)", in: folder)
            }
        }
    }

    try sizes.joined(separator: "\n").write(
        to: folder.appendingPathComponent("sizes.txt"),
        atomically: true,
        encoding: .utf8
    )
    #expect(windows.count == 4)
    #expect(!windows.contains { $0.isVisible })
    #expect(!NSApplication.shared.isActive)
}
