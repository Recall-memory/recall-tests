import AppKit

struct PermissionGuideDesktop: Equatable {
    struct Window: Equatable {
        let owner: String
        let process: pid_t
        let layer: Int
        let frame: CGRect
        var area: CGFloat { frame.width * frame.height }
    }

    static let settingsBundle = "com.apple.systempreferences"
    static let questionOwners: Set<String> = [
        "universalAccessAuthWarn", "UserNotificationCenter", "CoreServicesUIAgent",
        "SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "tccd",
        "com.apple.appkit.xpc.openAndSavePanelService",
    ]

    static let startQuestionOwner = "UserNotificationCenter"
    static let nobody: pid_t = -1

    static let ownLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.normalWindow)), Int(CGWindowLevelForKey(.floatingWindow)),
    ]

    var settings: CGRect?
    var questions: [CGRect] = []
    var isSettingsRunning = true
    var isInFront = true

    static func read(
        windows: [Window],
        settingsProcess: pid_t?,
        frontmost: pid_t?,
        own: pid_t
    ) -> Self {
        guard let settingsProcess else {
            return Self(settings: nil, isSettingsRunning: false, isInFront: false)
        }
        let theirs = windows.filter { $0.process == settingsProcess && $0.layer == 0 }
        let main = theirs.max { $0.area < $1.area }
        let sheets = windows.filter { window in
            questionOwners.contains(window.owner)
                || window.owner.hasPrefix("Open and Save Panel Service")
                || (window.process == settingsProcess && window != main && window.layer == 0)
                || (window.process == own && frontmost == own && ownLayers.contains(window.layer))
        }
        return Self(
            settings: main?.frame,
            questions: sheets.map(\.frame),
            isSettingsRunning: true,
            isInFront: frontmost == settingsProcess || frontmost == own
        )
    }

    @MainActor private static var names: [pid_t: String] = [:]

    @MainActor
    private static func name(of process: pid_t, shown: String?) -> String {
        if let known = names[process] { return known }
        let app = NSRunningApplication(processIdentifier: process)
        let name = app?.executableURL?.lastPathComponent ?? shown ?? ""
        names[process] = name
        return name
    }

    @MainActor
    static func forgetNames() {
        names = [:]
    }

    static func windowsOnScreen() -> [[CFString: Any]] {
        CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[CFString: Any]] ?? []
    }

    @MainActor
    static func hasStartQuestion(in windows: [[CFString: Any]] = windowsOnScreen()) -> Bool {
        windows.contains { info in
            guard let process = info[kCGWindowOwnerPID] as? pid_t else { return false }
            let shown = info[kCGWindowOwnerName] as? String
            return name(of: process, shown: shown) == startQuestionOwner
        }
    }

    @MainActor
    static func current(own: pid_t = getpid()) -> Self {
        let settings = NSRunningApplication.runningApplications(
            withBundleIdentifier: settingsBundle
        ).first { !$0.isTerminated }
        guard let settings else {
            return read(windows: [], settingsProcess: nil, frontmost: nil, own: own)
        }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let list = windowsOnScreen()
        let panels = Set(NSApp.windows.filter { $0 is PermissionGuidePanel }.map(\.windowNumber))
        let windows = list.compactMap { info -> Window? in
            guard !panels.contains(info[kCGWindowNumber] as? Int ?? 0),
                let process = info[kCGWindowOwnerPID] as? pid_t,
                let bounds = info[kCGWindowBounds] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return Window(
                owner: name(of: process, shown: info[kCGWindowOwnerName] as? String),
                process: process,
                layer: info[kCGWindowLayer] as? Int ?? 0,
                frame: CGRect(
                    x: frame.minX,
                    y: top - frame.maxY,
                    width: frame.width,
                    height: frame.height
                )
            )
        }
        return read(
            windows: windows,
            settingsProcess: settings.processIdentifier,
            frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            own: own
        )
    }
}
