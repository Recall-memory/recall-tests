import Darwin
import Foundation
import RecallCore

struct UpdateReportedStatus {
    var pid: Int32?
    var writtenAt: Date
    var databaseOpen = false
    var failed = false
    var holdsUnsavedChoice = false

    func isLater(than owner: Int32, orSince start: Date) -> Bool {
        if let pid, pid != owner { return true }
        return writtenAt >= start.addingTimeInterval(-1)
    }

    static func read(in dataDirectory: URL) -> Self? {
        let url = AppStatusFile.url(in: dataDirectory)
        guard let data = try? Data(contentsOf: url),
            let changed = try? FileManager.default.attributesOfItem(atPath: url.path)[
                .modificationDate
            ] as? Date
        else { return nil }
        return read(data, changed: changed)
    }

    static func read(_ data: Data, changed: Date) -> Self {
        let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let written = (fields["writtenAt"] as? String).flatMap {
            try? Date($0, strategy: .iso8601)
        }
        return Self(
            pid: (fields["pid"] as? NSNumber)?.int32Value,
            writtenAt: written ?? changed,
            databaseOpen: fields["databaseOpen"] as? Bool == true,
            failed: fields["state"] as? String == AppStatus.State.error.rawValue
                && fields["keychainBlocked"] as? Bool != true,
            holdsUnsavedChoice: fields["holdsUnsavedChoice"] as? Bool == true
        )
    }
}

package struct UpdateWayBackGuard {
    struct Platform {
        var uptime: () -> TimeInterval
        var pause: () -> Void
        var ownBundle: () -> URL?
        var ownCode: () throws -> Data
        var alive: (Int32, Date?) -> Bool
        var running: (String) -> (pid: Int32, start: Date)?
        var runningAnywhere: () -> Bool
        var installing: (String) -> Bool
        var status: () -> UpdateReportedStatus?
        var unsavedPause: () -> Bool
        var open: (String) -> Void
        var stop: (Int32, String) -> Bool
        var tell: (String) -> Void
        var now: () -> Date
    }

    let store: UpdateWayBack
    let platform: Platform

    package init(dataDirectory: URL) {
        self.init(
            store: UpdateWayBack(dataDirectory: dataDirectory),
            platform: .live(dataDirectory: dataDirectory)
        )
    }

    init(store: UpdateWayBack, platform: Platform) {
        self.store = store
        self.platform = platform
    }

    static let notRecording =
        "Recall isn’t working after an update, so nothing is being recorded. Your history is still on this Mac. Open Recall to check it. If it doesn’t open, download Recall again and replace the copy in the same folder."

    static let settingsMissing =
        "Recall isn’t working after an update, and its settings file is missing, so nothing is being recorded. Your history is still on this Mac. Put config.json back in Recall’s data folder. An older copy may miss your latest choices, so check it first. Then Recall may go back to the version from before the update."

    static let staysClosed =
        "Recall stopped while a pause or a choice in Settings wasn’t saved. It stays closed, so nothing is being recorded. Your history is still on this Mac. If your disk is full, free up some space first. Then open Recall. It may start recording, so pause it again if you want it paused, and check Settings → Recording."

    static let refusalsAllowed = 2
    static let leftoverChecks = 5

    private enum Ending {
        case dismissed
        case working
        case left(UpdateWayBackWatch.Sight)
        case unsavedChoice
        case goBack(stopping: Int32?)
    }

    package static func dataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        guard environment[DataDirectory.environmentKey] == nil,
            let home = getpwuid(getuid())?.pointee.pw_dir
        else { return nil }
        return RecallConfig.defaultDataDirectory(
            home: URL(fileURLWithPath: String(cString: home), isDirectory: true)
        )
    }

    @discardableResult
    package func run(expecting code: Data) throws -> UpdateWayBack.Result? {
        let record = try store.record()
        guard platform.ownBundle()?.path == store.copy.path, record.code == code,
            try platform.ownCode() == code
        else {
            throw UpdateWayBack.Failure.changed
        }
        var watch = watch(record)
        var refusals = 0
        while true {
            switch follow(record, &watch) {
            case .dismissed:
                clearUnlessPreparing()
                return nil
            case .working:
                try? store.forgetCopy()
                return nil
            case .left(let sight):
                try? store.forgetCopy()
                warn(sight, record)
                return nil
            case .unsavedChoice:
                guard watch.updatedTo == nil else {
                    return stay(result(.choiceNotSaved, record, watch))
                }
                guard sight(record).installed == record.version else {
                    let ending = result(.couldNotGoBack, record, watch)
                    platform.tell(ending.line)
                    return ending
                }
                try? store.forgetCopy()
                platform.tell(Self.staysClosed)
                return nil
            case .goBack(let pid):
                if let result = goBack(record, watch, stopping: pid) { return result }
                refusals += 1
                if refusals >= Self.refusalsAllowed, platform.running(record.app) == nil {
                    return stay(result(.couldNotGoBack, record, watch))
                }
                watch.again(at: platform.uptime())
            }
        }
    }

    private func clearUnlessPreparing() {
        if (try? store.record()) == nil, !store.isPreparing { try? store.forgetCopy() }
    }

    private func watch(_ record: UpdateWayBack.Record) -> UpdateWayBackWatch {
        UpdateWayBackWatch(
            version: record.version,
            hadLibrary: record.hadLibrary,
            at: platform.uptime()
        )
    }

    private func follow(
        _ record: UpdateWayBack.Record,
        _ watch: inout UpdateWayBackWatch
    ) -> Ending {
        var toldOfSettings = false
        var waiting: Int32?
        while (try? store.record()) == record {
            let sight = sight(record)
            if sight.health == .noLibrary, store.settingsAreLost { waiting = sight.running }
            if let waiting, sight.running == waiting, sight.health != .working {
                watch.again(at: platform.uptime())
                platform.pause()
                continue
            }
            switch watch.next(sight, at: platform.uptime()) {
            case .wait: platform.pause()
            case .open:
                guard !holdsUnsavedChoice(record) else { return .unsavedChoice }
                platform.open(record.app)
            case .finished: return .working
            case .leave: return .left(sight)
            case .goBack where store.settingsAreLost:
                if !toldOfSettings { platform.tell(Self.settingsMissing) }
                toldOfSettings = true
                watch.again(at: platform.uptime())
                platform.pause()
            case .goBack(let pid): return .goBack(stopping: pid)
            }
        }
        return .dismissed
    }

    private func warn(
        _ sight: UpdateWayBackWatch.Sight,
        _ record: UpdateWayBack.Record
    ) {
        guard !sight.ownerAlive, sight.health != .working,
            sight.running == nil || sight.health != .starting,
            sight.running != nil || !platform.runningAnywhere()
        else { return }
        let staysClosed = sight.running == nil && holdsUnsavedChoice(record)
        platform.tell(staysClosed ? Self.staysClosed : Self.notRecording)
    }

    func sight(_ record: UpdateWayBack.Record) -> UpdateWayBackWatch.Sight {
        var sight = UpdateWayBackWatch.Sight()
        sight.ownerAlive = platform.alive(record.owner, record.ownerStart)
        guard !sight.ownerAlive else { return sight }
        sight.installing = platform.installing(record.app)
        sight.missing = !UpdateWayBack.exists(URL(fileURLWithPath: record.app))
        sight.installed = try? UpdateWayBack.facts(of: URL(fileURLWithPath: record.app)).version
        guard let process = platform.running(record.app) else { return sight }
        sight.running = process.pid
        if let status = platform.status(), (status.pid ?? process.pid) == process.pid,
            status.isLater(than: record.owner, orSince: process.start)
        {
            sight.health =
                status.databaseOpen ? .working : status.failed ? .noLibrary : .starting
        }
        return sight
    }

    private func result(
        _ outcome: UpdateWayBack.Result.Outcome,
        _ record: UpdateWayBack.Record,
        _ watch: UpdateWayBackWatch
    ) -> UpdateWayBack.Result {
        UpdateWayBack.Result(
            outcome: outcome,
            failed: watch.updatedTo ?? "the update",
            version: record.version,
            at: platform.now()
        )
    }

    private func stay(_ ending: UpdateWayBack.Result) -> UpdateWayBack.Result {
        store.forgetResult()
        try? store.finish(ending)
        platform.tell(ending.line)
        return ending
    }

    private func choicesAreSaved(_ record: UpdateWayBack.Record) throws {
        try store.settingsCanBeSaved()
        guard !holdsUnsavedChoice(record) else { throw UpdateWayBack.Failure.choiceNotSaved }
    }

    private func holdsUnsavedChoice(_ record: UpdateWayBack.Record) -> Bool {
        if platform.unsavedPause() { return true }
        guard let status = platform.status(), status.holdsUnsavedChoice else { return false }
        return status.isLater(than: record.owner, orSince: record.savedAt)
    }

    private func goBack(
        _ record: UpdateWayBack.Record,
        _ watch: UpdateWayBackWatch,
        stopping pid: Int32?
    ) -> UpdateWayBack.Result? {
        let sawUpdate = watch.updatedTo != nil
        let ending = result(.wentBack, record, watch)
        do {
            try store.mayGoBack(record, sawUpdate: sawUpdate)
            try store.settingsAreReadable(record)
            try choicesAreSaved(record)
            try store.finish(ending)
            if let pid, !platform.stop(pid, record.app) {
                throw UpdateWayBack.Failure.unavailable
            }
            if pid != nil { waitForLeftovers(of: record.app) }
            try store.goBack(record, sawUpdate: sawUpdate) {
                guard platform.running(record.app) == nil, !platform.installing(record.app) else {
                    throw UpdateWayBack.Failure.inUse
                }
                try choicesAreSaved(record)
                try store.finish(ending)
            }
        } catch UpdateWayBack.Failure.inUse {
            store.forgetResult()
            return nil
        } catch UpdateWayBack.Failure.historyChanged {
            return stay(result(.historyChanged, record, watch))
        } catch UpdateWayBack.Failure.choiceNotSaved {
            return stay(result(.choiceNotSaved, record, watch))
        } catch UpdateWayBack.Failure.settingsChanged {
            return stay(result(.settingsChanged, record, watch))
        } catch {
            return stay(result(.couldNotGoBack, record, watch))
        }
        platform.open(record.app)
        var after = self.watch(record)
        switch follow(record, &after) {
        case .left(let sight):
            try? store.forgetCopy()
            warn(sight, record)
        case .dismissed:
            clearUnlessPreparing()
        case .unsavedChoice:
            try? store.forgetCopy()
            platform.tell(Self.staysClosed)
        case .goBack:
            try? store.forgetCopy()
            warn(sight(record), record)
        case .working: try? store.forgetCopy()
        }
        return ending
    }

    private func waitForLeftovers(of app: String) {
        for _ in 0..<Self.leftoverChecks {
            guard platform.running(app) != nil else { return }
            platform.pause()
        }
    }

    static func app(
        at path: String,
        among processes: [Int32],
        inspect: (Int32) -> UpdateProcessProbe = UpdateProcessProbe.inspect,
        parent: (Int32) -> Int32? = UpdateProcessProbe.parent
    ) -> (pid: Int32, start: Date)? {
        var helper: (pid: Int32, start: Date)?
        for pid in processes {
            guard case .running(path, let start) = inspect(pid) else { continue }
            guard let owner = parent(pid), case .running(path, _) = inspect(owner) else {
                return (pid, start)
            }
            if helper == nil { helper = (pid, start) }
        }
        return helper
    }

    static func isInstaller(_ path: String, for app: String) -> Bool {
        path.hasSuffix("/Autoupdate")
            && (path.hasPrefix(app + "/Contents/Frameworks/Sparkle.framework/")
                || path.contains("/io.github.harsha0912.recall/org.sparkle-project.Sparkle/"))
    }
}

extension UpdateWayBackGuard.Platform {
    static func live(dataDirectory: URL) -> Self {
        let signal = UnsavedPauseSignal(dataDirectory: dataDirectory)
        return Self(
            uptime: { TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 },
            pause: { Thread.sleep(forTimeInterval: 1) },
            ownBundle: ownBundle,
            ownCode: {
                guard let bundle = ownBundle() else { throw UpdateWayBack.Failure.unavailable }
                return try UpdateWayBack.codeHash(of: bundle)
            },
            alive: { pid, began in
                guard let start = UpdateProcessProbe.inspect(pid).start else { return false }
                return began == nil || start == began
            },
            running: { app in
                UpdateWayBackGuard.app(at: app + "/Contents/MacOS/RecallApp", among: processes())
            },
            runningAnywhere: {
                processes().contains {
                    path(of: $0)?.hasSuffix(".app/Contents/MacOS/RecallApp") == true
                }
            },
            installing: { app in
                processes().contains { pid in
                    path(of: pid).map { UpdateWayBackGuard.isInstaller($0, for: app) } == true
                }
            },
            status: { UpdateReportedStatus.read(in: dataDirectory) },
            unsavedPause: { signal.isOn },
            open: { app in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-g", app]
                guard (try? process.run()) != nil else { return }
                process.waitUntilExit()
            },
            stop: { pid, app in
                let path = app + "/Contents/MacOS/RecallApp"
                for (signal, tries) in [(SIGTERM, 100), (SIGKILL, 50)] {
                    guard case .running(path, _) = UpdateProcessProbe.inspect(pid) else { break }
                    kill(pid, signal)
                    for _ in 0..<tries where UpdateProcessProbe.inspect(pid) != .gone {
                        usleep(100_000)
                    }
                }
                return UpdateProcessProbe.inspect(pid) == .gone
            },
            tell: { line in
                CFUserNotificationDisplayNotice(
                    0,
                    kCFUserNotificationCautionAlertLevel,
                    nil,
                    nil,
                    nil,
                    "Recall isn’t recording" as CFString,
                    line as CFString,
                    nil
                )
            },
            now: Date.init
        )
    }

    static func runsAnything(in bundle: URL) -> Bool {
        processes().contains { path(of: $0)?.hasPrefix(bundle.path + "/") == true }
    }

    private static func ownBundle() -> URL? {
        path(of: getpid()).map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
        }
    }

    private static func path(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func processes() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let size = Int32(pids.count * MemoryLayout<Int32>.size)
        let found = proc_listallpids(&pids, size)
        return found > 0 ? pids.prefix(Int(found)).filter { $0 > 0 } : []
    }
}

package enum UpdateGuardLaunch {
    package static func start(command: URL, code: Data) throws {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw UpdateWayBack.Failure.unavailable
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw UpdateWayBack.Failure.unavailable
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )
        for descriptor in 0...2 as ClosedRange<Int32> {
            posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
        }
        let arguments: [String] = [command.path, "update-guard", code.base64EncodedString()]
        let words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, command.path, &actions, &attributes, words, environ) == 0 else {
            throw UpdateWayBack.Failure.unavailable
        }
    }
}
