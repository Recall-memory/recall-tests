import AppKit
import RecallCore
import RecallKit
import RecallStorage

@MainActor
enum WindowCost {
    private struct Reading {
        let main: Double
        let wall: Double
        let instructions: UInt64
        let pageIns: UInt64

        static var now: Reading {
            var usage = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &usage) { place in
                place.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            return Reading(
                main: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000,
                wall: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000,
                instructions: usage.ri_instructions,
                pageIns: usage.ri_pageins
            )
        }
    }

    private static let controller = SearchPanelController()
    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-window-cost-\(UUID().uuidString)")

    static func run() {
        let kinds = CommandLine.arguments.dropFirst()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            for (index, kind) in kinds.enumerated() { await measure(kind, index + 1) }
            try? FileManager.default.removeItem(at: folder)
            exit(EXIT_SUCCESS)
        }
        app.run()
    }

    private static func measure(_ kind: String, _ turn: Int) async {
        var state = MenuState()
        state.isDatabaseOpen = true
        let items = made
        let start = Reading.now
        if kind == "settings" {
            let settings = SettingsModel(
                check: {
                    PermissionReport(
                        accessibility: .granted, screenRecording: .granted, microphone: .granted)
                },
                dataDirectory: folder,
                usage: { nil },
                handle: { _ in }
            )
            settings.present(.first, state: state)
            controller.show(search: nil, state: state, settings: settings) { _ in true }
        } else {
            controller.show(search: nil, state: state) { _ in true }
            if let model = controller.model {
                model.accept(SearchResponse(items: items, mode: .keyword), for: model.request)
            }
        }
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.window?.displayIfNeeded()
        let shown = Reading.now
        try? await Task.sleep(for: .milliseconds(1500))
        let rested = Reading.now
        let isUp = controller.window?.isVisible == true
        let size = controller.window?.frame.size ?? .zero
        print(
            "COST \(kind) \(turn)",
            "shown \(number(shown.main - start.main)) wall \(number(shown.wall - start.wall))",
            "rested \(number(rested.main - start.main))",
            "instructions \(rested.instructions - start.instructions)",
            "pageins \(rested.pageIns - start.pageIns)",
            "visible \(isUp) size \(Int(size.width))x\(Int(size.height))"
        )
        fflush(stdout)
        controller.dismiss()
        try? await Task.sleep(for: .milliseconds(400))
    }

    private static func number(_ value: Double) -> String { String(format: "%.2f", value) }

    private static var made: [SearchItem] {
        (0..<30).map { index in
            let text = "Synthetic guest house \(index), 120 a night, breakfast included"
            let moment = Moment(
                timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(index) * 60),
                appName: ["Safari", "Notes", "Mail"][index % 3],
                bundleID: "test.synthetic",
                windowTitle: "Synthetic",
                text: text,
                source: .accessibility
            )
            return SearchItem(source: .screen(moment), snippet: text, score: 1, foundBy: [.keyword])
        }
    }
}
