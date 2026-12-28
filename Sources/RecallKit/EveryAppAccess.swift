import AppKit
import ApplicationServices
import Foundation

public enum EveryAppAccess {
    static let keyName = "kAXTrustedCheckOptionTargetBundleIdentifier"
    static let everyAppName = "kAXTrustedCheckTargetAllApplications"
    static let unlikelyChoice = "com.apple.dock"

    public static func readsOnlyChosenApps() -> Bool {
        readsOnlyChosenApps(
            isTrusted: { AXIsProcessTrusted() },
            symbol: symbol,
            ask: { AXIsProcessTrustedWithOptions($0) },
            isRefused: isDockRefused
        )
    }

    public static func surelyReadsEveryApp() -> Bool {
        surelyReadsEveryApp(symbol: symbol, ask: { AXIsProcessTrustedWithOptions($0) })
    }

    static func surelyReadsEveryApp(
        symbol: (String) -> CFString?,
        ask: (CFDictionary) -> Bool
    ) -> Bool {
        guard let key = symbol(keyName), let everyApp = symbol(everyAppName) else { return true }
        return ask([key: everyApp] as CFDictionary)
    }

    private static func isDockRefused() -> Bool {
        let docks = NSRunningApplication.runningApplications(withBundleIdentifier: unlikelyChoice)
        guard let dock = docks.first else { return false }
        let element = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            == .apiDisabled
    }

    static func readsOnlyChosenApps(
        isTrusted: () -> Bool,
        symbol: (String) -> CFString?,
        ask: (CFDictionary) -> Bool,
        isRefused: () -> Bool
    ) -> Bool {
        guard let key = symbol(keyName), let everyApp = symbol(everyAppName), isTrusted() else {
            return false
        }
        return !ask([key: everyApp] as CFDictionary)
            && !ask([key: unlikelyChoice as CFString] as CFDictionary)
            && isRefused() && isTrusted()
    }

    static func symbol(_ name: String) -> CFString? {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return address.assumingMemoryBound(to: CFString?.self).pointee
    }
}

@MainActor
public final class ChosenAppsWatch {
    private let interval: TimeInterval
    private let ask: () -> Bool
    private var last: (answer: Bool, at: TimeInterval)?

    public init(
        interval: TimeInterval = 10,
        ask: @escaping () -> Bool = EveryAppAccess.readsOnlyChosenApps
    ) {
        self.interval = interval
        self.ask = ask
    }

    public func current(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let last, now - last.at < interval { return last.answer }
        let answer = ask()
        last = (answer, now)
        return answer
    }
}
