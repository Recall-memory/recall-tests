import AppKit
import Foundation

@MainActor
enum Ghost {
    nonisolated static let life = 5.0
    nonisolated static let launches = stride(from: 22.0, to: 95, by: 9).map { $0 }
    private static var windows: [NSWindow] = []

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        for index in 0..<3 {
            let window = NSWindow(
                contentRect: NSRect(x: 100 + index * 30, y: 100, width: 500, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.title = "Invisible \(index)"
            window.contentView?.display()
            windows.append(window)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + life + 5) { exit(0) }
        app.run()
    }

    nonisolated static func listed(_ processIDs: Set<Int32>) -> (all: Int, visible: Int) {
        let list =
            CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = list.filter {
            processIDs.contains(($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0)
        }
        let visible = mine.filter { $0[kCGWindowIsOnscreen as String] as? Bool == true }
        return (mine.count, visible.count)
    }

    nonisolated static func keepStarting(
        _ program: String, with arguments: [String], atOnce: Int, go: String
    ) async throws -> Int {
        var start: Double?
        for _ in 0..<600 where start == nil {
            start = Pointer.start(from: go)
            if start == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let start else { return 0 }
        let root = FileManager.default.temporaryDirectory
        var started = 0
        for launch in launches {
            let wait = start + launch - Date().timeIntervalSince1970
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            var running: [Process] = []
            var folders: [URL] = []
            for _ in 0..<atOnce {
                let folder = root.appendingPathComponent("ghost-\(UUID().uuidString)")
                folders.append(folder)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = arguments.map {
                    $0.replacingOccurrences(of: "FOLDER", with: folder.path)
                }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    running.append(process)
                    started += 1
                } catch {
                    say("ghosts could not start one: \(error.localizedDescription)")
                }
            }
            try await Task.sleep(for: .seconds(life - 1))
            let found = listed(Set(running.map(\.processIdentifier)))
            let alive = running.count { $0.isRunning }
            say("ghosts at \(f(launch)) s: \(alive) running, windows \(found.all), visible \(found.visible)")
            try await Task.sleep(for: .seconds(1))
            for process in running where process.isRunning { process.terminate() }
            try await Task.sleep(for: .milliseconds(500))
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
        }
        return started
    }
}

@MainActor
enum Vault {
    nonisolated static let bundleID = "test.example.vault"
    nonisolated static let life = 3.0
    nonisolated static let helperLife = 6.5
    private static var window: NSWindow?

    static func run(helper: String?) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        let made = NSWindow(
            contentRect: NSRect(
                x: screen.minX + (helper == nil ? 420 : 60), y: screen.minY + 60, width: 340,
                height: 260
            ),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        made.isReleasedWhenClosed = false
        made.title = "Made-up vault"
        made.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        made.level = .floating
        made.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        window = made
        if let helper {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["vault"]
            try? process.run()
        }
        let end = helper == nil ? helperLife : life
        DispatchQueue.main.asyncAfter(deadline: .now() + end) { exit(0) }
        app.run()
    }
}
