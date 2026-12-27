import AppKit
import CoreGraphics
import IOKit.ps
import IOKit.pwr_mgt
import RecallKit

@MainActor
final class SessionWatcher: SystemStateSource {
    fileprivate nonisolated static let canSystemSleep: UInt32 = 0xE000_0270
    fileprivate nonisolated static let systemWillSleep: UInt32 = 0xE000_0280
    fileprivate nonisolated static let systemHasPoweredOn: UInt32 = 0xE000_0300

    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var deliver: (SystemEvent, SleepAcknowledgement?) -> Void = { _, _ in }
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var powerSource: CFRunLoopSource?
    private var onBattery: Bool?
    private let powerQueue = DispatchQueue(label: "io.github.harsha0912.recall.power")
    fileprivate nonisolated let early: EarlyStop?

    init(early: EarlyStop? = nil) { self.early = early }

    func start(deliver: @escaping @MainActor (SystemEvent, SleepAcknowledgement?) -> Void) {
        self.deliver = deliver
        let workspace = NSWorkspace.shared.notificationCenter
        if !registerForSystemPower() {
            watch(workspace, NSWorkspace.willSleepNotification, .sleep)
            watch(workspace, NSWorkspace.didWakeNotification, .wake)
        }
        watch(workspace, NSWorkspace.screensDidSleepNotification, .displaySleep)
        watch(workspace, NSWorkspace.screensDidWakeNotification, .displayWake)
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification, .sessionResign)
        watch(workspace, NSWorkspace.sessionDidBecomeActiveNotification, .sessionActive)
        let distributed = DistributedNotificationCenter.default()
        let named: [(String, SystemEvent)] = [
            ("com.apple.screenIsLocked", .lock),
            ("com.apple.screenIsUnlocked", .unlock),
            ("com.apple.screensaver.didstart", .screensaverStart),
            ("com.apple.screensaver.didstop", .screensaverStop),
        ]
        for (name, event) in named {
            watch(distributed, Notification.Name(name), event)
        }
        watchPowerSource()
    }

    func stop() {
        for (center, token) in tokens {
            center.removeObserver(token)
        }
        tokens = []
        if let powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
            self.powerSource = nil
        }
        if notifier != 0 {
            IODeregisterForSystemPower(&notifier)
            notifier = 0
        }
        if let notifyPort {
            IONotificationPortDestroy(notifyPort)
            self.notifyPort = nil
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
            rootPort = 0
        }
    }

    func probe() -> SessionProbe { Self.currentProbe() }

    nonisolated static func readsLocked() -> Bool? {
        EarlyStop.isLocked(in: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    nonisolated static func currentProbe() -> SessionProbe { .current() }

    private func watch(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        _ event: SystemEvent
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deliver(event, nil) }
        }
        tokens.append((center, token))
    }

    private func registerForSystemPower() -> Bool {
        let context = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(context, &notifyPort, powerChanged, &notifier)
        guard rootPort != 0, let notifyPort else { return false }
        IONotificationPortSetDispatchQueue(notifyPort, powerQueue)
        return true
    }

    fileprivate func power(message: UInt32, token: Int) {
        let port = rootPort
        switch message {
        case Self.canSystemSleep:
            IOAllowPowerChange(port, token)
        case Self.systemWillSleep:
            deliver(.sleep, SleepAcknowledgement { IOAllowPowerChange(port, token) })
        case Self.systemHasPoweredOn:
            deliver(.wake, nil)
        default:
            break
        }
    }

    private func watchPowerSource() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard
            let source = IOPSNotificationCreateRunLoopSource(Self.powerSourceCallback, context)?
                .takeRetainedValue()
        else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = source
        onBattery = BatteryCheck.isOnBattery()
    }

    private static let powerSourceCallback: IOPowerSourceCallbackType = { context in
        guard let context else { return }
        let watcher = Unmanaged<SessionWatcher>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { watcher.powerSourceChanged() }
    }

    private func powerSourceChanged() {
        let battery = BatteryCheck.isOnBattery()
        guard battery != onBattery else { return }
        onBattery = battery
        deliver(battery ? .powerBattery : .powerAdapter, nil)
    }
}

private func powerChanged(
    context: UnsafeMutableRawPointer?,
    service: io_service_t,
    message: UInt32,
    argument: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let watcher = Unmanaged<SessionWatcher>.fromOpaque(context).takeUnretainedValue()
    let token = Int(bitPattern: argument)
    if message == SessionWatcher.systemWillSleep { watcher.early?.sleepBegan() }
    if message == SessionWatcher.systemHasPoweredOn { watcher.early?.sleepEnded() }
    RunLoop.main.perform(inModes: [.common]) {
        MainActor.assumeIsolated { watcher.power(message: message, token: token) }
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}
