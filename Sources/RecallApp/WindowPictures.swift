import AppKit
import CoreVideo
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallServer
import RecallStorage

@testable import RecallScreen

private final class KeysInMemory: KeyStore {
    private var keys: [String: Data] = [:]

    func readKey(named name: KeyName) throws -> Data? { keys["\(name)"] }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        guard keys["\(name)"] == nil else { return false }
        keys["\(name)"] = key
        return true
    }
}

@MainActor
enum WindowPictures {
    private static let panel = SearchPanelController()
    private static var made = 0
    private static var problems: [String] = []

    static func run(into folder: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true)
                try await draw(into: folder)
            } catch {
                problems.append("stopped: \(error)")
            }
            for problem in problems { print("PROBLEM \(problem)") }
            print("CHECKS: \(made) pictures, \(problems.count) problems")
            fflush(stdout)
            exit(problems.isEmpty ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        app.run()
    }

    private static func draw(into folder: URL) async throws {
        let workspace = NSWorkspace.shared
        print("Reduce Transparency: \(workspace.accessibilityDisplayShouldReduceTransparency)")
        print("Increase Contrast: \(workspace.accessibilityDisplayShouldIncreaseContrast)")
        let data = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-window-pictures-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let context = CaptureContext(
            config: RecallConfig(dataDirectory: data),
            hardware: .heavy,
            database: try RecallDatabase.open(in: data, keyStore: KeysInMemory()),
            mediaFiles: LazyMediaFiles {
                try EncryptedFileStore(dataDirectory: data, key: DatabaseKey.random())
            }
        )
        let search = PanelSearch(
            context: context,
            search: ServiceSearch(database: context.database, engine: nil)
        )
        try await fill(context)
        for app in ["com.apple.TextEdit", "com.example.synthetic"] {
            _ = try ConfigFile.setAppHide(app, duration: .always, dataDirectory: data)
        }
        for entry in [ExclusionEntry.app("com.apple.TextEdit"), .site("synthetic.example")] {
            _ = try ConfigFile.setExclusion(entry, on: true, dataDirectory: data)
        }
        var state = MenuState()
        state.isDatabaseOpen = true
        panel.recentOpened = { _, session in session.player.capture = { .recording } }

        for look in [NSAppearance.Name.aqua, .darkAqua] {
            for theme in WindowTheme.allCases {
                NSApp.appearance = NSAppearance(named: look)
                UserDefaults.standard.set(theme.rawValue, forKey: WindowTheme.key)
                let label = "\(theme.rawValue)-\(look == .aqua ? "light" : "dark")"
                func shoot(_ name: String) async throws {
                    try await picture(folder.appendingPathComponent("\(label)-\(name)"))
                }

                panel.show(search: search, state: state) { _ in true }
                await wait("\(label) search") { panel.model?.items.isEmpty == false }
                try await shoot("search")
                panel.model?.request.query = "Search what you saw or heard"
                try await shoot("typed")
                panel.model?.request.query = ""
                await wait("\(label) empty again") { panel.model?.items.isEmpty == false }
                if theme == .clear || theme == .sunrise {
                    compose("\u{304B}")
                    try await shoot("composing")
                    compose("")
                    try await shoot("cancelled")
                    compose("\u{304B}")
                    if let editor = panel.window?.firstResponder as? NSTextView {
                        editor.insertText("", replacementRange: editor.markedRange())
                    }
                    try await shoot("deleted")
                }
                panel.dismiss()
                let settings = SettingsModel(
                    check: {
                        PermissionReport(
                            accessibility: .granted,
                            screenRecording: .granted,
                            microphone: .granted
                        )
                    },
                    dataDirectory: data,
                    usage: { nil },
                    handle: { _ in }
                )
                settings.present(.first, state: state)
                panel.show(search: search, state: state, settings: settings) { _ in true }
                try await shoot("settings")
                panel.dismiss()

                let fresh = Date().addingTimeInterval(-6)
                try context.database.moments.insert(
                    Moment(
                        timestamp: fresh,
                        appName: "Notes",
                        bundleID: "test.Notes",
                        windowTitle: "Synthetic",
                        text: "Synthetic list for the garden",
                        source: .accessibility,
                        updatedAt: fresh.addingTimeInterval(5)
                    )
                )
                try await movie(context, fresh.addingTimeInterval(1))
                panel.showRecent(search: search, state: state) { _ in true }
                await wait("\(label) live page") {
                    panel.model?.timeline?.player.canShow == true
                }
                panel.model?.timeline?.player.chooseSpan(3_600)
                await wait("\(label) replay") {
                    let player = panel.model?.timeline?.player
                    return player?.canShow == true && player?.image != nil
                }
                try await shoot("replay")
                panel.dismiss()
            }
        }
    }

    private static func compose(_ text: String) {
        guard let editor = panel.window?.firstResponder as? NSTextView else {
            problems.append("nobody is typing")
            return
        }
        editor.setMarkedText(
            text,
            selectedRange: NSRange(location: text.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        print(
            "COMPOSING \(editor.hasMarkedText()), the search has",
            "\(panel.model?.request.query.count ?? -1) letters"
        )
    }

    private static func wait(_ what: String, until isDone: () -> Bool) async {
        for _ in 0..<200 where !isDone() { try? await Task.sleep(for: .milliseconds(50)) }
        if !isDone() { problems.append("\(what) never finished loading") }
    }

    private static func picture(_ file: URL) async throws {
        try await Task.sleep(for: .milliseconds(900))
        guard let window = panel.window, let view = window.contentView, window.isVisible,
            let screen = NSScreen.screens.first
        else {
            problems.append("\(file.lastPathComponent): no window")
            return
        }
        let place = window.frame
        let camera = Process()
        camera.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        camera.arguments = [
            "-x",
            "-R\(Int(place.minX)),\(Int(screen.frame.maxY - place.maxY)),\(Int(place.width)),\(Int(place.height))",
            file.path + "-screen.png",
        ]
        try camera.run()
        while camera.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        if camera.terminationStatus != 0 {
            problems.append("\(file.lastPathComponent): screencapture \(camera.terminationStatus)")
        }
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: file.path + "-memory.png"))
        }
        made += 1
    }

    private static func fill(_ context: CaptureContext) async throws {
        let now = Date()
        let words = [
            ("Safari", "Synthetic guest house, 120 a night, breakfast included"),
            ("Mail", "Synthetic message: does this week work for everyone?"),
            ("Notes", "Synthetic trip plan: book a room, ask about a late check-in"),
            ("Safari", "Synthetic hotel list, a quiet room next to the garden"),
        ]
        for (index, word) in words.enumerated() {
            let start = now.addingTimeInterval(-600 + Double(index) * 150)
            try context.database.moments.insert(
                Moment(
                    timestamp: start,
                    appName: word.0,
                    bundleID: "test.\(word.0)",
                    windowTitle: "Synthetic",
                    text: word.1,
                    source: .accessibility,
                    updatedAt: start.addingTimeInterval(60)
                )
            )
            try await movie(context, start.addingTimeInterval(0.1))
        }
        try context.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: now.addingTimeInterval(-400),
                endedAt: now.addingTimeInterval(-392),
                speaker: "Speaker 1",
                text: "Synthetic speech about a room."
            )
        )
    }

    private static func movie(_ context: CaptureContext, _ start: Date) async throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 192, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let frame = buffer else { return }
        CVPixelBufferLockBaseAddress(frame, [])
        if let base = CVPixelBufferGetBaseAddress(frame) {
            let count = CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame) / 4
            base.initializeMemory(as: UInt32.self, repeating: 0xff4a_90d9, count: count)
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let encoder = try SegmentEncoder(width: 320, height: 192)
        _ = try await encoder.append(frame, at: 0)
        _ = try await encoder.append(frame, at: 0.75)
        let movie = try await encoder.finish(at: 1.5)
        _ = try SegmentSaver(database: context.database, mediaFiles: context.mediaFiles).save(
            ClosedSegment(
                displayID: 1,
                startedAt: start,
                endedAt: start.addingTimeInterval(1.5),
                width: 320,
                height: 192,
                movie: movie,
                frames: [
                    KeptFrame(capturedAt: start, offsetMilliseconds: 0),
                    KeptFrame(capturedAt: start.addingTimeInterval(0.75), offsetMilliseconds: 750),
                ],
                copies: []
            )
        )
    }
}
