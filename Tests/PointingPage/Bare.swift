import AppKit
import Foundation

@testable import RecallScreen

@MainActor
enum Bare {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        var looks: [[OnScreenWindow]] = []
        var isHidden = false
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                looks.append(OnScreenWindow.all())
                if !isHidden, looks.count == 10 {
                    report("shown", looks)
                    app.presentationOptions = [.hideDock, .hideMenuBar]
                    looks = []
                    isHidden = true
                } else if isHidden, looks.count == 30 {
                    report("hidden active \(app.isActive)", Array(looks.dropFirst(6)))
                    exit(0)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
    }

    private static func report(_ label: String, _ looks: [[OnScreenWindow]]) {
        let counts = looks.map(\.count)
        let empty = counts.count { $0 == 0 }
        let layers = Set(looks.joined().map(\.layer)).sorted()
        say(
            "bare \(label) windows \(counts.min() ?? 0) to \(counts.max() ?? 0), "
                + "none in \(empty) of \(counts.count) looks, layers \(layers)"
        )
    }
}
