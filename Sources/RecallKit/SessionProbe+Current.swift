import CoreGraphics
import Foundation

extension SessionProbe {
    public static func current() -> SessionProbe {
        var probe = currentSession()
        probe.displayAsleep =
            CGMainDisplayID() == kCGNullDirectDisplay
            || CGDisplayIsAsleep(CGMainDisplayID()) != 0
        return probe
    }

    package static func currentSession() -> SessionProbe {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return SessionProbe(
            screenLocked: session?["CGSSessionScreenIsLocked"] as? Bool,
            onConsole: session?[kCGSessionOnConsoleKey as String] as? Bool
        )
    }
}
