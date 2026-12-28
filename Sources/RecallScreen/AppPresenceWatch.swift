import AppKit

final class AppPresenceWatch {
    static let interruptions: [Notification.Name] = [
        NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
        NSWorkspace.sessionDidResignActiveNotification,
        NSWorkspace.sessionDidBecomeActiveNotification,
    ]
    static let changes: [Notification.Name] = [
        NSWorkspace.didLaunchApplicationNotification,
        NSWorkspace.didTerminateApplicationNotification,
    ]

    private let center: NotificationCenter
    private let mainThread: MainThreadWatch
    private let runningApps: NSKeyValueObservation
    private var observers: [NSObjectProtocol] = []

    init(
        _ presence: AppPresence,
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        runLoop: CFRunLoop = CFRunLoopGetMain()
    ) {
        self.center = center
        mainThread = MainThreadWatch(on: runLoop) { _ in presence.lostTrack() }
        runningApps = presence.watchRunningApps()
        for name in Self.interruptions {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    presence.lostTrack()
                }
            )
        }
        for name in Self.changes {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: nil) { note in
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    presence.appChanged(
                        (app as? NSRunningApplication).map { RunningApp(RunningApp.Listed($0)) }
                    )
                }
            )
        }
        presence.lostTrack()
    }

    func stop() {
        mainThread.stop()
        runningApps.invalidate()
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }

    deinit { stop() }
}
